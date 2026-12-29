//! Replace the public motion directory without transcoding JPEG image data.
use super::{Album, Embedded};
use crate::jpeg_export::{self, AppSegment, JpegSegment, MpEntry, MPF_APP2_IDENTIFIER};
use crate::motion_photo_export::{merge_google_jpeg_motion_xmp, namespace_kind};
use quick_xml::events::{BytesStart, Event};
use quick_xml::reader::NsReader;
use quick_xml::Writer;
use std::collections::BTreeMap;

const XMP: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";
const OPPO: &str = "http://ns.oplus.com/photos/1.0/camera/";
const VIVO: &str = "http://ns.vivo.com/photos/1.0/camera/";

/// An OPPO target carries only the fields the camera actually supplied.
/// The primary video can be shorter than the original multi-stream suffix.
fn vendor_fields(
    xmp: &[u8],
    photo: &Embedded<'_>,
    vivo: &mut BTreeMap<String, String>,
) -> Result<Vec<u8>, String> {
    let text = std::str::from_utf8(xmp).map_err(|_| "JPEG XMP is not UTF-8")?;
    let mut reader = NsReader::from_reader(text.as_bytes());
    let mut writer = Writer::new(Vec::new());
    loop {
        let event = reader.read_event().map_err(|e| e.to_string())?;
        let event = match event {
            Event::Start(ref start) | Event::Empty(ref start) => {
                let mut edited = BytesStart::new(start.name().as_ref().to_string());
                for attr in start.attributes() {
                    let attr = attr.map_err(|e| e.to_string())?;
                    let (ns, local) = reader.resolver().resolve_attribute(attr.key);
                    let key = attr.key.as_ref();
                    let value = attr.value.as_ref();
                    let declaration = key.starts_with("xmlns:");
                    if namespace_kind(&ns, VIVO) {
                        if photo.album == Album::Vivo {
                            let value = attr
                                .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                                .map_err(|e| e.to_string())?;
                            vivo.insert(format!("VCamera:{}", local.as_ref()), value.into_owned());
                        }
                        continue;
                    }
                    if declaration && value == VIVO {
                        continue;
                    }
                    if namespace_kind(&ns, OPPO) || (declaration && value == OPPO) {
                        if photo.album != Album::Oppo {
                            continue;
                        }
                        if local.as_ref() == "VideoLength" {
                            edited.push_attribute((key, photo.video.len().to_string().as_str()));
                            continue;
                        }
                        if local.as_ref().ends_with("PresentationTimestampUs") {
                            if let Some(pts) = photo.timestamp {
                                edited.push_attribute((key, pts.to_string().as_str()));
                            }
                            continue;
                        }
                    }
                    edited.push_attribute(attr);
                }
                if matches!(event, Event::Empty(_)) {
                    Event::Empty(edited)
                } else {
                    Event::Start(edited)
                }
            }
            Event::Eof => break,
            other => other,
        };
        writer.write_event(event).map_err(|e| e.to_string())?;
    }
    Ok(writer.into_inner())
}

/// Only the version has a default. Source and media-kit identifiers belong
/// to the capturing camera. Keep these fields on the new motion description.
fn add_vivo_reference(xmp: &[u8], mut fields: BTreeMap<String, String>) -> Result<Vec<u8>, String> {
    fields
        .entry("VCamera:VMotionPhotoVersion".into())
        .or_insert_with(|| "1".into());
    let mut reader = quick_xml::Reader::from_reader(xmp);
    let mut writer = Writer::new(Vec::new());
    loop {
        let event = reader.read_event().map_err(|e| e.to_string())?;
        match event {
            Event::Start(mut start)
                if start
                    .try_get_attribute("GCamera:MotionPhoto")
                    .map_err(|e| e.to_string())?
                    .is_some() =>
            {
                start.push_attribute(("xmlns:VCamera", VIVO));
                for (name, value) in fields {
                    start.push_attribute((name.as_str(), value.as_str()));
                }
                writer
                    .write_event(Event::Start(start))
                    .map_err(|e| e.to_string())?;
                let mut bytes = writer.into_inner();
                bytes.extend_from_slice(&xmp[reader.buffer_position() as usize..]);
                return Ok(bytes);
            }
            Event::Eof => return Err("missing vivo Motion Photo XMP description".into()),
            _ => writer.write_event(event).map_err(|e| e.to_string())?,
        }
    }
}

fn segment(marker: u8, payload: &[u8]) -> Result<Vec<u8>, String> {
    jpeg_export::app_segment_bytes(&AppSegment { marker, payload })
}

pub(super) fn motion_xmp(
    photo: &Embedded<'_>,
    original: Option<&[u8]>,
    gain_bytes: Option<u64>,
) -> Result<Vec<u8>, String> {
    let mut vivo = BTreeMap::new();
    let packet = original
        .map(|xmp| vendor_fields(xmp, photo, &mut vivo))
        .transpose()?;
    let merged = merge_google_jpeg_motion_xmp(
        packet.as_deref(),
        gain_bytes,
        photo.video_mime,
        photo.video.len() as u64,
        photo.timestamp,
    )?;
    if photo.album == Album::Vivo {
        add_vivo_reference(&merged, vivo)
    } else {
        Ok(merged)
    }
}

pub(super) struct Layout {
    primary_end: usize,
    gain_end: usize,
    xmp: Option<JpegSegment>,
    mpf: Option<(JpegSegment, [MpEntry; 2])>,
}

impl Layout {
    pub(super) fn parse(still: &[u8], gain_bytes: Option<u64>) -> Result<Self, String> {
        let primary = jpeg_export::scan_jpeg_image_at(still, 0)?;
        let first = primary.range.end;
        let gain_end = if still[first..].starts_with(&[0xff, 0xd8]) {
            jpeg_export::scan_jpeg_image_at(still, first)?.range.end
        } else {
            first
        };
        if still[gain_end..].starts_with(&[0xff, 0xd8]) {
            return Err("more than one auxiliary JPEG cannot be mapped to a single GainMap".into());
        }
        if (gain_end - first) as u64 != gain_bytes.unwrap_or(0) {
            return Err("Motion Photo GainMap length disagrees with the adjacent JPEG".into());
        }
        let mut xmp = None;
        let mut mpf = None;
        for s in primary.segments {
            let payload = &still[s.payload.clone()];
            if s.marker == 0xe1 && payload.starts_with(XMP) {
                if xmp.replace(s).is_some() {
                    return Err("multiple primary JPEG XMP packets".into());
                }
            } else if s.marker == 0xe2 && payload.starts_with(MPF_APP2_IDENTIFIER) {
                if mpf.is_some() {
                    return Err("multiple primary MPF indices".into());
                }
                let tiff = s.payload.start + MPF_APP2_IDENTIFIER.len();
                let index = jpeg_export::parse_mp_index(&still[tiff..s.payload.end])?;
                let [base, gain] = index.entries.as_slice() else {
                    return Err("expected two images in Motion Photo MPF".into());
                };
                // Some cameras report a stale primary size. Locate the auxiliary
                // image by its TIFF-relative offset and the actual JPEG boundary.
                if gain_end == first
                    || tiff.checked_add(gain.data_offset as usize) != Some(first)
                    || gain.image_size as usize != gain_end - first
                {
                    return Err("MPF does not identify the adjacent gain JPEG".into());
                }
                mpf = Some((s, [*base, *gain]));
            }
        }
        Ok(Self {
            primary_end: first,
            gain_end,
            xmp,
            mpf,
        })
    }

    pub(super) fn end(&self) -> usize {
        self.gain_end
    }

    pub(super) fn has_gain_map(&self) -> bool {
        self.gain_end != self.primary_end
    }

    pub(super) fn write(&self, still: &[u8], photo: &Embedded<'_>) -> Result<Vec<u8>, String> {
        let gain = &still[self.primary_end..self.gain_end];
        let xmp = self.xmp.as_ref();
        let merged = motion_xmp(
            photo,
            xmp.map(|s| &still[s.payload.start + XMP.len()..s.payload.end]),
            (!gain.is_empty()).then_some(gain.len() as u64),
        )?;
        let app1 = segment(0xe1, &[XMP, &merged].concat())?;
        let xmp_range = xmp.map_or(2..2, |s| s.range.clone());
        let mut primary = Vec::with_capacity(self.primary_end + app1.len());
        primary.extend_from_slice(&still[..xmp_range.start]);
        primary.extend_from_slice(&app1);
        primary.extend_from_slice(&still[xmp_range.end..self.primary_end]);

        if let Some((s, original)) = &self.mpf {
            let mut entries = *original;
            // The XMP segment can precede or follow APP2. MP offsets are
            // relative to the MPF TIFF header, image sizes are absolute.
            let app2_start = if s.range.start >= xmp_range.end {
                s.range.start - xmp_range.len() + app1.len()
            } else {
                s.range.start
            };
            let size = primary.len() - s.range.len()
                + jpeg_export::mp_index_payload_len(entries.len())?
                + 4;
            entries[0].image_size = size.try_into().map_err(|_| "MPF primary exceeds u32")?;
            entries[1].data_offset = (size - app2_start - 8)
                .try_into()
                .map_err(|_| "MPF offset exceeds u32")?;
            let app2 = segment(0xe2, &jpeg_export::make_mp_index_payload(&entries)?)?;
            primary.splice(app2_start..app2_start + s.range.len(), app2);
        }
        primary.extend_from_slice(gain);
        if self.mpf.is_some() {
            jpeg_export::index_dual_layer_jpeg(&primary)?;
        }
        Ok(primary)
    }
}
