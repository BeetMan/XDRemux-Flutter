//! Single-file Android Motion Photo export. The target gallery selects
//! metadata, independently of the JPEG / HEIC container.
mod jpeg;
mod vivo;

use super::{
    pack_heic, pack_jpeg, validate_motion_output_path, validate_video,
    GoogleMotionPhotoTarget as Container, MotionPhotoExport, PresentationTimestampSource,
};
use crate::{jpeg_export_heif, live_photo_publish, motion_photo, progress};
use serde_json::{json, Value};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Album {
    Standard,
    Oppo,
    Xiaomi,
    Vivo,
    Samsung,
    Huawei,
    Honor,
}

impl Album {
    fn name(self) -> &'static str {
        match self {
            Self::Standard => "android-standard",
            Self::Oppo => "oppo",
            Self::Xiaomi => "xiaomi",
            Self::Vivo => "vivo",
            Self::Samsung => "samsung",
            Self::Huawei => "huawei",
            Self::Honor => "honor",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    album: Album,
    format: Option<Container>,
    allow_lossy: bool,
    allow_fallback: bool,
}

impl Request {
    pub(crate) fn parse(value: &Value) -> Result<Option<Self>, String> {
        let Some(target) = value.get("androidMotionTarget") else {
            return Ok(None);
        };
        let album = match target.as_str() {
            Some("android-standard" | "standard" | "google") => Album::Standard,
            Some("oppo") => Album::Oppo,
            Some("xiaomi") => Album::Xiaomi,
            Some("vivo") => Album::Vivo,
            Some("samsung") => Album::Samsung,
            Some("huawei") => Album::Huawei,
            Some("honor") => Album::Honor,
            _ => return Err(format!("unknown androidMotionTarget: {target}")),
        };
        let format = match value.get("motionFormat").and_then(Value::as_str) {
            None | Some("source") => None,
            Some("jpeg" | "jpg") => Some(Container::Jpeg),
            Some("heic") => Some(Container::Heic),
            Some(v) => return Err(format!("unknown motionFormat: {v}")),
        };
        Ok(Some(Self {
            album,
            format,
            allow_lossy: value["allowLossy"] == true,
            allow_fallback: value["allowMotionFallback"] == true,
        }))
    }

    fn inspect<'a>(&self, data: &'a [u8]) -> Result<Embedded<'a>, String> {
        let asset = motion_photo::parse_motion_photo(data)?
            .ok_or("input is not an embedded Motion Photo")?;
        let source = if data.starts_with(&[0xff, 0xd8]) {
            Container::Jpeg
        } else if data.get(4..8) == Some(b"ftyp") {
            Container::Heic
        } else {
            return Err("Motion Photo still must be JPEG or HEIC".into());
        };
        let container = self.format.unwrap_or(source);
        if source == Container::Jpeg && container == Container::Heic {
            return Err(
                "JPEG Motion Photo cannot be remuxed as HEIC; select JPEG or source".into(),
            );
        }
        let album = match self.album {
            Album::Huawei if asset.huawei_metadata.is_some() && container == Container::Heic => {
                Album::Huawei
            }
            Album::Huawei | Album::Honor if !self.allow_fallback => {
                let reason = match self.album {
                    Album::Huawei => {
                        "Huawei requires an existing OpenHarmony HEIC with its appended movie"
                    }
                    _ => "Honor has no verified native Motion Photo writer",
                };
                return Err(format!(
                    "{reason}; confirm Android standard output with --allow-fallback"
                ));
            }
            Album::Huawei | Album::Honor => Album::Standard,
            Album::Oppo | Album::Xiaomi | Album::Vivo if container == Container::Heic => {
                Album::Standard
            }
            target => target,
        };
        let lossy = source != container;
        if lossy && !self.allow_lossy {
            return Err("HEIC to JPEG re-encodes the still and any supported HDR gain map; confirm with --allow-lossy".into());
        }
        let timestamp = asset.presentation_timestamp_us.filter(|t| *t >= 0);
        if album == Album::Xiaomi && timestamp.is_none() {
            return Err("Xiaomi JPEG requires a known presentation timestamp".into());
        }
        let still = data
            .get(..asset.still_range.end as usize)
            .ok_or("invalid still range")?;
        let (_, range) = motion_photo::split_video_ranges(data, &asset);
        let video = data
            .get(range.start as usize..range.end as usize)
            .ok_or("invalid primary video range")?;
        let video_mime = validate_video(video)?;
        let preserve_source = album == Album::Huawei
            || (album == Album::Vivo
                && source == Container::Jpeg
                && range.end == data.len() as u64
                && vivo::camera_original(video)?);
        let vivo_frame = if album == Album::Vivo && !preserve_source {
            Some(vivo::cover_frame(timestamp)?)
        } else {
            None
        };
        let gain = match asset.items.as_slice() {
            [_, _] => None,
            [_, aux, _] if aux.semantic.eq_ignore_ascii_case("GainMap") => Some(aux),
            _ => return Err("Motion Photo contains unsupported auxiliary resources".into()),
        };
        let jpeg = if source == Container::Jpeg {
            if gain.is_some_and(|g| !g.mime.eq_ignore_ascii_case("image/jpeg") || g.length == 0) {
                return Err("JPEG Motion Photo needs a nonempty JPEG GainMap".into());
            }
            Some(jpeg::Layout::parse(still, gain.map(|g| g.length))?)
        } else if gain.is_some_and(|g| {
            g.length != 0
                || !(g.mime.eq_ignore_ascii_case("image/heic")
                    || g.mime.eq_ignore_ascii_case("image/heif"))
        }) {
            return Err(
                "HEIC Motion Photo needs a GainMap shared with the primary container".into(),
            );
        } else {
            None
        };
        let mut omitted = Vec::new();
        if data.ends_with(b"SEFT") {
            omitted.push("samsungSEF");
            if (source == Container::Jpeg
                && jpeg
                    .as_ref()
                    .is_some_and(|j| still[j.end()..].windows(4).any(|s| s == b"ftyp")))
                || data[range.end as usize..].windows(4).any(|s| s == b"ftyp")
            {
                omitted.push("samsungAutoPlayVideo");
            }
        }
        if let Some(meta) = &asset.vendor_metadata {
            if meta.stream_count > 1 {
                omitted.push("oppoPreviewVideo");
            }
            if range.end < asset.video_range.end {
                omitted.push("oppoPrivateTrailer");
            }
        }
        if let Some(layout) = &jpeg {
            let rest = &still[layout.end()..];
            if vivo::is_ext_info(rest) {
                if album != Album::Vivo {
                    omitted.push("vivoExtInfo");
                }
            } else if !data.ends_with(b"SEFT") && rest.iter().any(|&v| v != 0) {
                return Err("unmapped data between JPEG images and primary video".into());
            }
        }
        if range.end < data.len() as u64
            && !data.ends_with(b"SEFT")
            && asset.vendor_metadata.is_none()
        {
            if asset.huawei_metadata.is_none() {
                return Err("unmapped trailing Motion Photo resource".into());
            }
            if !preserve_source {
                omitted.push("huaweiTrailer");
            }
        }
        let jpeg_gain_map = if lossy {
            let plan = jpeg_export_heif::plan_motion_jpeg(still)?;
            if plan.omits_auxiliary_images {
                omitted.push("heifAuxiliaryImages");
            }
            Some(plan.gain_map)
        } else {
            jpeg.as_ref().map(jpeg::Layout::has_gain_map)
        };
        Ok(Embedded {
            still,
            video,
            video_mime,
            jpeg,
            jpeg_gain_map,
            shared_gain: source == Container::Heic && gain.is_some(),
            album,
            container,
            lossy,
            timestamp,
            preserve_source,
            vivo_frame,
            omitted,
            timestamp_source: asset.presentation_source,
            source_kind: asset.source_kind,
        })
    }

    pub(crate) fn plan(&self, input: &str, data: &[u8]) -> Value {
        let path = Path::new(input);
        match self.inspect(data) {
            Ok(photo) => {
                let stem = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or("motion");
                let stem = stem.strip_suffix("_MP").unwrap_or(stem);
                let (ext, container) = match photo.container {
                    Container::Heic => ("heic", "heic"),
                    Container::Jpeg => ("jpg", "jpeg"),
                };
                json!({
                    "success":true,"convertible":true,"requestSatisfied":false,
                    "inputName":path.file_name().and_then(|s|s.to_str()), "isMotionPhoto":true,
                    "policy":{"admitted":true}, "motion":photo.receipt(self),
                    "output":{"fileName":format!("{stem}_MP.{ext}"),"container":container,"lossy":photo.lossy}
                })
            }
            Err(reason) => json!({"success":true,"convertible":false, "convertError":reason,
                               "refusalKind":"request","requestSatisfied":false}),
        }
    }

    pub(crate) fn convert(
        &self,
        input: &str,
        output: &str,
        quality: u8,
        handle: u32,
    ) -> Result<Value, String> {
        let out = Path::new(output);
        if out
            .ancestors()
            .any(|p| p.extension().is_some_and(|s| s.eq_ignore_ascii_case("pvt")))
        {
            return Err("cannot publish a Motion Photo inside a Live Photo package".into());
        }
        if out.try_exists().map_err(|e| e.to_string())? {
            return Err(format!("Motion Photo output already exists: {output}"));
        }
        let data = std::fs::read(input).map_err(|e| format!("read Motion Photo: {e}"))?;
        let photo = self.inspect(&data)?;
        validate_motion_output_path(out, photo.container)?;
        progress::check_cancelled_for(handle)?;
        let bytes = if photo.preserve_source {
            std::borrow::Cow::Borrowed(data.as_slice())
        } else {
            std::borrow::Cow::Owned(photo.render(quality)?.bytes)
        };
        progress::check_cancelled_for(handle)?;
        if let Some(dir) = out.parent().filter(|d| !d.as_os_str().is_empty()) {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        let mut publication = live_photo_publish::Publication::new(false);
        publication.stage_file(out, &bytes)?;
        publication
            .finish("motion", || {
                progress::check_cancelled_for(handle)?;
                live_photo_publish::compare_file(out, &bytes)
            })
            .map_err(|e| e.to_string())?;
        let mode = match photo.album {
            Album::Vivo | Album::Huawei => photo.layout(),
            _ => photo.container.as_str(),
        };
        Ok(json!({
            "success":true,"stage":"done","cancelled":false,"outputValid":true,
            "mode":mode,"container":if photo.container==Container::Jpeg{"jpeg"}else{"heic"},
            "lossy":photo.lossy,"motion":photo.receipt(self),
            "jpegQuality":photo.lossy.then_some(quality),
            "verified":["motionPhoto","embeddedVideo","presentationTime"]
        }))
    }
}

struct Embedded<'a> {
    still: &'a [u8],
    jpeg: Option<jpeg::Layout>,
    jpeg_gain_map: Option<bool>,
    shared_gain: bool,
    video: &'a [u8],
    video_mime: &'static str,
    album: Album,
    container: Container,
    lossy: bool,
    preserve_source: bool,
    vivo_frame: Option<u32>,
    timestamp: Option<i64>,
    timestamp_source: Option<String>,
    source_kind: String,
    omitted: Vec<&'static str>,
}

impl Embedded<'_> {
    fn layout(&self) -> &'static str {
        match self.album {
            Album::Huawei => "openharmony-original",
            Album::Vivo if self.preserve_source => "vivo-original",
            Album::Vivo => "vivo-combined",
            Album::Samsung | Album::Standard => "android-standard",
            album => album.name(),
        }
    }

    fn receipt(&self, request: &Request) -> Value {
        json!({
            "target":request.album.name(), "effectiveTarget":self.album.name(),
            "layout":self.layout(), "vivoImageTime":self.vivo_frame,
            "jpegGainMap":self.jpeg_gain_map,
            "requiresFallbackConfirmation": self.album != request.album
                && matches!(request.album, Album::Huawei | Album::Honor),
            "sourceKind":self.source_kind, "presentationTimestampUs":self.timestamp,
            "presentationSource":self.timestamp_source, "videoBytes":self.video.len(),
            "videoMime":self.video_mime, "omittedResources":self.omitted,
        })
    }

    fn render(&self, quality: u8) -> Result<MotionPhotoExport, String> {
        let provenance = if self.timestamp.is_some() {
            PresentationTimestampSource::EmbeddedMotionPhoto
        } else {
            PresentationTimestampSource::Unknown
        };
        match self.container {
            Container::Heic => pack_heic(
                self.still,
                self.video,
                self.video_mime,
                self.timestamp,
                provenance,
                self.shared_gain,
            ),
            Container::Jpeg => {
                let prepared = match &self.jpeg {
                    Some(layout) => layout.write(self.still, self)?,
                    None if self.jpeg_gain_map == Some(true) => {
                        jpeg_export_heif::export_static_hdr_jpeg_from_heif_with_xmp_and_quality(
                            self.still,
                            quality,
                            |len| jpeg::motion_xmp(self, None, Some(len as u64)).map(Some),
                        )?
                        .bytes
                    }
                    None => {
                        let jpeg = jpeg_export_heif::motion_sdr_jpeg(self.still, quality)?;
                        jpeg::Layout::parse(&jpeg, None)?.write(&jpeg, self)?
                    }
                };
                pack_jpeg(
                    &prepared,
                    self.video,
                    prepared.len(),
                    &self.vivo_frame.map(vivo::ext_info).unwrap_or_default(),
                    self.video_mime,
                    self.timestamp,
                    provenance,
                )
            }
        }
    }
}
