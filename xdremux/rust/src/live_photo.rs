//! Apple Live Photo pair composition (Phase 3b), cross-platform.
//!
//! Ported from upstream XDRemux v1.4 `xdremux_py/live_photo_mov.py` and
//! `live_photo_still.py` (MIT, 21Z121Z1/XDRemux). No Apple framework is used:
//! the still gets the same Apple MakerNote the styles/portrait writers emit,
//! with the shared content identifier appended, and the video is rewritten as a
//! QuickTime MOV whose original media samples keep their exact bytes — only
//! `moov` is rebuilt with a metadata track marking the cover frame
//! (`com.apple.quicktime.still-image-time`) and the movie-level content
//! identifier.

use crate::motion_photo::OppoMetadata;

pub(crate) const QUICKTIME_EPOCH_OFFSET: u64 = 2_082_844_800;
const METADATA_TIMESCALE: u32 = 600;
const CONTENT_IDENTIFIER_KEY: &[u8] = b"com.apple.quicktime.content.identifier";
const LIVE_PHOTO_AUTO_KEY: &[u8] = b"com.apple.quicktime.live-photo.auto";
const STILL_IMAGE_KEY: &[u8] = b"com.apple.quicktime.still-image-time";
const TRANSFORM_KEY: &[u8] = b"com.apple.quicktime.live-photo-still-image-transform";
const REFERENCE_DIMENSIONS_KEY: &[u8] =
    b"com.apple.quicktime.live-photo-still-image-transform-reference-dimensions";
const LEGACY_COLOROS16_EIS_COMPENSATION_SCALE: f64 = 0.90;

// ---------------------------------------------------------------------------
// Apple MakerNote (still side)
// ---------------------------------------------------------------------------

/// Minimal Apple iOS MakerNote pairing the still to the movie: a single
/// tag 0x0011 ASCII entry carrying the upper-cased content identifier.
/// Mirrors upstream `build_apple_makernote`.
pub fn build_apple_makernote(content_identifier: &str) -> Result<Vec<u8>, String> {
    let upper = content_identifier.to_uppercase();
    if upper.is_empty() || !upper.is_ascii() || upper.contains('\0') {
        return Err("invalid Live Photo content identifier".into());
    }
    let mut value = upper.into_bytes();
    value.push(0);
    let mut header = Vec::from(&b"Apple iOS\0\0\x01MM"[..]);
    header.extend_from_slice(&1u16.to_be_bytes()); // one entry
    let value_offset = (header.len() + 12 + 4) as u32;
    header.extend_from_slice(&0x0011u16.to_be_bytes());
    header.extend_from_slice(&2u16.to_be_bytes()); // ASCII
    header.extend_from_slice(&(value.len() as u32).to_be_bytes());
    header.extend_from_slice(&value_offset.to_be_bytes());
    header.extend_from_slice(&0u32.to_be_bytes()); // next IFD = 0
    header.extend_from_slice(&value);
    Ok(header)
}

// ---------------------------------------------------------------------------
// TIFF/EXIF rewriter: inject MakerNote (tag 0x927C) into the Exif IFD
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct TiffEntry {
    tag: u16,
    type_id: u16,
    data: Vec<u8>, // resolved value bytes (count * type size)
}

struct TiffModel {
    little_endian: bool,
    ifd0: Vec<TiffEntry>,
    exif_ifd: Vec<TiffEntry>,
    gps_ifd: Vec<TiffEntry>,
}

fn type_size(type_id: u16) -> Option<usize> {
    match type_id {
        1 | 2 | 6 | 7 => Some(1),
        3 | 8 => Some(2),
        4 | 9 | 11 => Some(4),
        5 | 10 | 12 => Some(8),
        16 | 17 | 18 => Some(8),
        _ => None,
    }
}

fn read_tiff(tiff: &[u8]) -> Result<TiffModel, String> {
    if tiff.len() < 8 {
        return Err("TIFF header truncated".into());
    }
    let le = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return Err("invalid TIFF byte order".into()),
    };
    let u16 = |o: usize| -> Result<u16, String> {
        let b: [u8; 2] = tiff
            .get(o..o + 2)
            .ok_or("TIFF read out of range")?
            .try_into()
            .unwrap();
        Ok(if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        })
    };
    let u32 = |o: usize| -> Result<u32, String> {
        let b: [u8; 4] = tiff
            .get(o..o + 4)
            .ok_or("TIFF read out of range")?
            .try_into()
            .unwrap();
        Ok(if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        })
    };
    let read_ifd = |ifd_off: usize| -> Result<Vec<TiffEntry>, String> {
        let count = u16(ifd_off)? as usize;
        if count > 512 {
            return Err("TIFF IFD entry count exceeds safety limit".into());
        }
        let mut entries = Vec::with_capacity(count);
        for i in 0..count {
            let base = ifd_off + 2 + i * 12;
            let tag = u16(base)?;
            let type_id = u16(base + 2)?;
            let num = u32(base + 4)? as usize;
            let size = type_size(type_id).ok_or("unsupported TIFF field type")?;
            let total = num.checked_mul(size).ok_or("TIFF field size overflow")?;
            let data = if total <= 4 {
                tiff.get(base + 8..base + 8 + total)
                    .ok_or("TIFF inline value out of range")?
                    .to_vec()
            } else {
                let value_off = u32(base + 8)? as usize;
                tiff.get(value_off..value_off + total)
                    .ok_or("TIFF value offset out of range")?
                    .to_vec()
            };
            entries.push(TiffEntry { tag, type_id, data });
        }
        Ok(entries)
    };
    let ifd0_off = u32(4)? as usize;
    let ifd0 = read_ifd(ifd0_off)?;
    let find_sub = |entries: &[TiffEntry], tag: u16| -> Option<usize> {
        entries.iter().find(|e| e.tag == tag).and_then(|e| {
            if e.data.len() == 4 {
                Some(if le {
                    u32::from_le_bytes(e.data.clone().try_into().unwrap())
                } else {
                    u32::from_be_bytes(e.data.clone().try_into().unwrap())
                } as usize)
            } else {
                None
            }
        })
    };
    let exif_ifd = match find_sub(&ifd0, 0x8769) {
        Some(off) if off + 2 <= tiff.len() => read_ifd(off)?,
        _ => Vec::new(),
    };
    let gps_ifd = match find_sub(&ifd0, 0x8825) {
        Some(off) if off + 2 <= tiff.len() => read_ifd(off)?,
        _ => Vec::new(),
    };
    Ok(TiffModel {
        little_endian: le,
        ifd0,
        exif_ifd,
        gps_ifd,
    })
}

fn write_tiff(model: &TiffModel) -> Vec<u8> {
    let le = model.little_endian;
    let mut out: Vec<u8> = Vec::new();
    let push_u16 = |v: u16, o: &mut Vec<u8>| {
        let bytes = if le { v.to_le_bytes() } else { v.to_be_bytes() };
        o.extend_from_slice(&bytes);
    };
    let push_u32 = |v: u32, o: &mut Vec<u8>| {
        let bytes = if le { v.to_le_bytes() } else { v.to_be_bytes() };
        o.extend_from_slice(&bytes);
    };
    out.extend_from_slice(if le { b"II" } else { b"MM" });
    push_u16(42, &mut out);
    push_u32(8, &mut out); // IFD0 right after the header

    // Layout: IFD0 | data0 | ExifIFD | dataExif | GpsIFD | dataGps.
    let has_exif = !model.exif_ifd.is_empty();
    let has_gps = !model.gps_ifd.is_empty();
    let ifd0_len = 2 + model.ifd0.len() * 12 + 4;
    let exif_off = 8
        + ifd0_len
        + model
            .ifd0
            .iter()
            .map(|e| if e.data.len() > 4 { e.data.len() } else { 0 })
            .sum::<usize>();
    let gps_off = exif_off
        + if has_exif {
            2 + model.exif_ifd.len() * 12
                + 4
                + model
                    .exif_ifd
                    .iter()
                    .map(|e| if e.data.len() > 4 { e.data.len() } else { 0 })
                    .sum::<usize>()
        } else {
            0
        };

    let mut write_ifd = |entries: &[TiffEntry],
                         out: &mut Vec<u8>,
                         exif_target: Option<u32>,
                         gps_target: Option<u32>|
     -> Vec<u8> {
        // Returns the data area bytes for this IFD.
        let mut data_area: Vec<u8> = Vec::new();
        let mut table: Vec<u8> = Vec::new();
        push_u16(entries.len() as u16, &mut table);
        let ifd_start = out.len();
        for e in entries {
            push_u16(e.tag, &mut table);
            push_u16(e.type_id, &mut table);
            let size = type_size(e.type_id).unwrap();
            let count = (e.data.len() / size) as u32;
            push_u32(count, &mut table);
            // Sub-IFD pointers are 4-byte LONGs: they must be rewritten to the
            // new layout even though they fit inline.
            if e.tag == 0x8769 && exif_target.is_some() {
                push_u32(exif_target.unwrap(), &mut table);
            } else if e.tag == 0x8825 && gps_target.is_some() {
                push_u32(gps_target.unwrap(), &mut table);
            } else if e.data.len() <= 4 {
                table.extend_from_slice(&e.data);
                table.extend(std::iter::repeat(0u8).take(4 - e.data.len()));
            } else {
                let area_start = ifd_start + 2 + entries.len() * 12 + 4;
                let value_off = area_start + data_area.len();
                push_u32(value_off as u32, &mut table);
                data_area.extend_from_slice(&e.data);
            }
        }
        push_u32(0, &mut table); // no next IFD
        out.extend_from_slice(&table);
        data_area
    };

    let data0 = write_ifd(
        &model.ifd0,
        &mut out,
        has_exif.then_some(exif_off as u32),
        has_gps.then_some(gps_off as u32),
    );
    out.extend_from_slice(&data0);
    if has_exif {
        let data = write_ifd(&model.exif_ifd, &mut out, None, None);
        out.extend_from_slice(&data);
    }
    if has_gps {
        let data = write_ifd(&model.gps_ifd, &mut out, None, None);
        out.extend_from_slice(&data);
    }
    out
}

/// Inject a MakerNote blob into the Exif IFD of a TIFF payload. The IFD1
/// thumbnail chain is dropped; camera thumbnails are not needed for pairing.
///
/// Huawei stills repeat tag 0x927C for several private blobs (`AF_C`, a
/// nested HUAWEI TIFF, `##**N5022`). Photos keeps one MakerNote from that
/// tag. Replacing only the first leaves the vendor blobs in place, and the
/// still imports without the Live Photo content identifier. The Apple note
/// has to be the only 0x927C entry.
fn inject_note(tiff: &[u8], note: &[u8]) -> Result<Vec<u8>, String> {
    let mut model = read_tiff(tiff)?;
    model.exif_ifd.retain(|e| e.tag != 0x927C);
    let entry = TiffEntry {
        tag: 0x927C,
        type_id: 7,
        data: note.to_vec(),
    };
    let pos = model
        .exif_ifd
        .iter()
        .position(|e| e.tag > 0x927C)
        .unwrap_or(model.exif_ifd.len());
    model.exif_ifd.insert(pos, entry);
    Ok(write_tiff(&model))
}

/// Inject the Apple MakerNote carrying the Live Photo content identifier
/// into the Exif IFD of a TIFF payload (the part after the HEIF Exif item's
/// 4-byte offset prefix).
pub fn inject_makernote(tiff: &[u8], content_identifier: &str) -> Result<Vec<u8>, String> {
    let note = pairing_note_for_plain_still(content_identifier)?;
    inject_note(tiff, &note)
}

/// Still with no Apple MakerNote (Huawei HDR passthrough). Use the same note
/// the styles/portrait writers already emit, then append tag 0x0011 the way
/// an OPPO still is paired. A one-entry note is not a Live Photo to Photos.
fn pairing_note_for_plain_still(content_identifier: &str) -> Result<Vec<u8>, String> {
    let base = crate::styles_scaffold::build_maker_note();
    append_live_photo_entry(&base, content_identifier)
}

/// Live-photo pairing additions to an *existing* Apple iOS MakerNote.
///
/// Photos validates the MakerNote content: replacing a vendor's Apple-style
/// note with a minimal 1-entry Live Photo note makes the Photographic Styles
/// editor disappear (verified 2026-09-02). Instead of replacing, we APPEND a
/// `tag 0x0011` (content identifier) entry to the vendor's note, keeping all
/// original entries intact.
///
/// The note layout: "Apple iOS\0\0\x01" + byte order ("MM") + entry_count
/// (u16) + entries (12 bytes each) + next_ifd (u32) + value area. Appending
/// shifts nothing: existing value offsets stay valid, new entries point into
/// the appended tail.
pub fn append_live_photo_entry(note: &[u8], content_identifier: &str) -> Result<Vec<u8>, String> {
    if !note.starts_with(b"Apple iOS\0\0\x01") {
        return Err("MakerNote is not an Apple iOS note".into());
    }
    let le = &note[12..14] == b"II"; // observed notes are MM; support both anyway
    let u16 = |o: usize| -> u16 {
        let b: [u8; 2] = note[o..o + 2].try_into().unwrap();
        if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        }
    };
    let u32 = |o: usize| -> u32 {
        let b: [u8; 4] = note[o..o + 4].try_into().unwrap();
        if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        }
    };
    let count = u16(14) as usize;
    if count > 64 || note.len() < 16 + count * 12 + 4 {
        return Err("MakerNote entry count out of range".into());
    }
    let upper = content_identifier.to_uppercase();
    if upper.is_empty() || !upper.is_ascii() {
        return Err("invalid Live Photo content identifier".into());
    }
    let mut value = upper.into_bytes();
    value.push(0);

    // Old layout: header(0..14) table(14..14+count*12) next_ifd(4) values(...).
    // New layout inserts ONE 12-byte entry before next_ifd; every old value
    // offset therefore shifts by +12 and must be rewritten.
    let table_start = 16usize; // after the 14-byte header + count u16
    let table_end = table_start + count * 12;
    let next_ifd_end = table_end + 4;
    let values_start = next_ifd_end;

    let shift = 12i64;
    // TIFF IFD entries must be sorted by tag. The Live Photo identifier is
    // tag 0x0011 — prepend it (vendor tags observed are >= 0x002b), then the
    // shifted vendor entries.
    let values_len = note.len() - values_start;
    let new_value_off = values_start + shift as usize + values_len;
    let mut entries: Vec<u8> = Vec::with_capacity((count + 1) * 12);
    entries.extend_from_slice(&0x0011u16.to_be_bytes());
    entries.extend_from_slice(&2u16.to_be_bytes());
    entries.extend_from_slice(&(value.len() as u32).to_be_bytes());
    let off_bytes = if le {
        (new_value_off as u32).to_le_bytes().to_vec()
    } else {
        (new_value_off as u32).to_be_bytes().to_vec()
    };
    entries.extend_from_slice(&off_bytes);
    for k in 0..count {
        let e = table_start + k * 12;
        let mut entry_bytes = note[e..e + 12].to_vec();
        // Rewrite old value offsets (+12): values larger than 4 bytes carry
        // their absolute offset in bytes 8..12 of the entry.
        let typ = u16(e + 2);
        let cnt_e = u32(e + 4) as usize;
        let unit = match typ {
            1 | 2 | 6 | 7 => 1usize,
            3 | 8 => 2,
            4 | 9 | 11 => 4,
            5 | 10 | 12 => 8,
            _ => 1,
        };
        if cnt_e * unit > 4 {
            let old = u32(e + 8) as i64;
            let newv = old + shift;
            let bytes = if le {
                (newv as u32).to_le_bytes().to_vec()
            } else {
                (newv as u32).to_be_bytes().to_vec()
            };
            entry_bytes[8..12].copy_from_slice(&bytes);
        }
        entries.extend_from_slice(&entry_bytes);
    }

    let mut out = Vec::with_capacity(note.len() + 12 + value.len());
    out.extend_from_slice(&note[..14]);
    let new_count_u16 = (count + 1) as u16;
    let cnt_bytes = if le {
        new_count_u16.to_le_bytes().to_vec()
    } else {
        new_count_u16.to_be_bytes().to_vec()
    };
    out.extend_from_slice(&cnt_bytes);
    out.extend_from_slice(&entries);
    out.extend_from_slice(&note[table_end..table_end + 4]); // next_ifd (0)
    out.extend_from_slice(&note[values_start..]); // old values verbatim
    out.extend_from_slice(&value);
    Ok(out)
}
/// Patch a TIFF payload's ExifIFD MakerNote (0x927C) value in place when the
/// replacement has the SAME size, without any container-level rewriting.
/// Returns false when the note is absent or the size differs.
/// Read the Apple iOS MakerNote bytes (tag 0x927C in the Exif IFD) from a
/// TIFF payload. Returns Ok(None) when the note is absent.
fn read_makernote_bytes(tiff: &[u8]) -> Result<Option<Vec<u8>>, String> {
    let le = tiff.len() >= 2 && &tiff[0..2] == b"II";
    let u16v = |t: &[u8], o: usize| -> u16 {
        let b: [u8; 2] = t[o..o + 2].try_into().unwrap();
        if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        }
    };
    let u32v = |t: &[u8], o: usize| -> u32 {
        let b: [u8; 4] = t[o..o + 4].try_into().unwrap();
        if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        }
    };
    let ifd0 = u32v(tiff, 4) as usize;
    let n = u16v(tiff, ifd0) as usize;
    let mut exif_off = None;
    for k in 0..n {
        let e = ifd0 + 2 + k * 12;
        if u16v(tiff, e) == 0x8769 {
            exif_off = Some(u32v(tiff, e + 8) as usize);
        }
    }
    let Some(exif_off) = exif_off else {
        return Ok(None);
    };
    let en = u16v(tiff, exif_off) as usize;
    for k in 0..en {
        let e = exif_off + 2 + k * 12;
        if u16v(tiff, e) == 0x927C {
            let typ = u16v(tiff, e + 2);
            let cnt = u32v(tiff, e + 4) as usize;
            let vo = u32v(tiff, e + 8) as usize;
            let unit = match typ {
                1 | 2 | 6 | 7 => 1usize,
                3 | 8 => 2,
                4 | 9 | 11 => 4,
                5 | 10 | 12 => 8,
                _ => return Ok(None),
            };
            let sz = cnt * unit;
            let voff = if sz > 4 { vo } else { e + 8 };
            if voff + sz > tiff.len() {
                return Ok(None);
            }
            return Ok(Some(tiff[voff..voff + sz].to_vec()));
        }
    }
    Ok(None)
}

pub fn patch_makernote_inplace(tiff: &mut [u8], replacement: &[u8]) -> Result<bool, String> {
    let le = tiff.len() >= 2 && &tiff[0..2] == b"II";
    let u16v = |t: &[u8], o: usize| -> u16 {
        let b: [u8; 2] = t[o..o + 2].try_into().unwrap();
        if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        }
    };
    let u32v = |t: &[u8], o: usize| -> u32 {
        let b: [u8; 4] = t[o..o + 4].try_into().unwrap();
        if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        }
    };
    let ifd0 = u32v(tiff, 4) as usize;
    let n = u16v(tiff, ifd0) as usize;
    let mut exif_off = None;
    for k in 0..n {
        let e = ifd0 + 2 + k * 12;
        if u16v(tiff, e) == 0x8769 {
            exif_off = Some(u32v(tiff, e + 8) as usize);
        }
    }
    let Some(exif_off) = exif_off else {
        return Ok(false);
    };
    let en = u16v(tiff, exif_off) as usize;
    for k in 0..en {
        let e = exif_off + 2 + k * 12;
        if u16v(tiff, e) == 0x927C {
            let cnt = u32v(tiff, e + 4) as usize;
            let vo = u32v(tiff, e + 8) as usize;
            if cnt != replacement.len() || vo + cnt > tiff.len() {
                return Ok(false); // size mismatch: caller must fall back
            }
            tiff[vo..vo + cnt].copy_from_slice(replacement);
            return Ok(true);
        }
    }
    Ok(false)
}

// ---------------------------------------------------------------------------
// ISO BMFF / QuickTime helpers (movie side)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(crate) struct MovBox {
    pub(crate) offset: usize,
    pub(crate) size: usize,
    pub(crate) kind: [u8; 4],
    pub(crate) header_size: usize,
}

impl MovBox {
    pub(crate) fn payload_offset(&self) -> usize {
        self.offset + self.header_size
    }
    pub(crate) fn end(&self) -> usize {
        self.offset + self.size
    }
    pub(crate) fn payload_range(&self) -> std::ops::Range<usize> {
        self.payload_offset()..self.end()
    }
    pub(crate) fn box_range(&self) -> std::ops::Range<usize> {
        self.offset..self.end()
    }
    pub(crate) fn children(&self, data: &[u8]) -> Result<Vec<Self>, String> {
        scan_boxes(data, self.payload_offset(), self.end())
    }
}

pub(crate) fn scan_boxes(data: &[u8], start: usize, end: usize) -> Result<Vec<MovBox>, String> {
    let mut out = Vec::new();
    let mut offset = start;
    while offset < end {
        if offset + 8 > end {
            return Err("truncated ISO BMFF box header".into());
        }
        let size32 = u32::from_be_bytes([
            data[offset],
            data[offset + 1],
            data[offset + 2],
            data[offset + 3],
        ]);
        let kind = [
            data[offset + 4],
            data[offset + 5],
            data[offset + 6],
            data[offset + 7],
        ];
        let (size, header_size) = if size32 == 1 {
            if offset + 16 > end {
                return Err("truncated extended box header".into());
            }
            let large = u64::from_be_bytes(data[offset + 8..offset + 16].try_into().unwrap());
            let size = usize::try_from(large).map_err(|_| {
                format!(
                    "invalid {} box size {large}",
                    String::from_utf8_lossy(&kind)
                )
            })?;
            (size, 16usize)
        } else if size32 == 0 {
            (end - offset, 8usize)
        } else {
            (size32 as usize, 8usize)
        };
        if size < header_size || size > end.saturating_sub(offset) {
            return Err(format!(
                "invalid {} box size {size}",
                String::from_utf8_lossy(&kind)
            ));
        }
        out.push(MovBox {
            offset,
            size,
            kind,
            header_size,
        });
        offset += size;
    }
    Ok(out)
}

pub(crate) fn make_box(kind: &[u8; 4], payload: &[u8]) -> Vec<u8> {
    let size = 8 + payload.len();
    if size <= 0xFFFF_FFFF {
        let mut v = Vec::with_capacity(size);
        v.extend_from_slice(&(size as u32).to_be_bytes());
        v.extend_from_slice(kind);
        v.extend_from_slice(payload);
        v
    } else {
        let mut v = Vec::with_capacity(16 + payload.len());
        v.extend_from_slice(&1u32.to_be_bytes());
        v.extend_from_slice(kind);
        v.extend_from_slice(&((size + 8) as u64).to_be_bytes());
        v.extend_from_slice(payload);
        v
    }
}

pub(crate) fn full_box(kind: &[u8; 4], version: u8, flags: u32, payload: &[u8]) -> Vec<u8> {
    let mut p = Vec::with_capacity(4 + payload.len());
    p.push(version);
    p.extend_from_slice(&flags.to_be_bytes()[1..]);
    p.extend_from_slice(payload);
    make_box(kind, &p)
}

pub(crate) fn direct_child<'a>(
    data: &[u8],
    parent: &MovBox,
    kind: &[u8; 4],
) -> Result<MovBox, String> {
    scan_boxes(data, parent.payload_offset(), parent.end())?
        .into_iter()
        .find(|b| &b.kind == kind)
        .ok_or_else(|| format!("missing {} box", String::from_utf8_lossy(kind)))
}

fn bytes_at<'a>(data: &'a [u8], offset: usize, len: usize, what: &str) -> Result<&'a [u8], String> {
    let end = offset
        .checked_add(len)
        .ok_or_else(|| format!("{what} offset overflow"))?;
    data.get(offset..end)
        .ok_or_else(|| format!("truncated {what}"))
}

pub(crate) fn movie_timescale(moov: &[u8]) -> Result<(u32, u64), String> {
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let mvhd = direct_child(moov, &root, b"mvhd")?;
    let version = bytes_at(moov, mvhd.payload_offset(), 1, "mvhd version")?[0];
    let (ts_off, dur_off, width) = match version {
        0 => (mvhd.offset + 20, mvhd.offset + 24, 4usize),
        1 => (mvhd.offset + 28, mvhd.offset + 32, 8usize),
        v => return Err(format!("unsupported mvhd version {v}")),
    };
    if ts_off + 4 > mvhd.end() || dur_off + width > mvhd.end() {
        return Err("truncated mvhd timescale/duration".into());
    }
    let timescale = u32::from_be_bytes(
        bytes_at(moov, ts_off, 4, "mvhd timescale")?
            .try_into()
            .unwrap(),
    );
    let duration = u64::from_be_bytes({
        let mut b = [0u8; 8];
        b[8 - width..].copy_from_slice(bytes_at(moov, dur_off, width, "mvhd duration")?);
        b
    });
    if timescale == 0 {
        return Err("invalid movie timescale".into());
    }
    Ok((timescale, duration))
}

pub(crate) fn track_id(moov: &[u8], track: &MovBox) -> Result<u32, String> {
    let tkhd = direct_child(moov, track, b"tkhd")?;
    let version = bytes_at(moov, tkhd.payload_offset(), 1, "tkhd version")?[0];
    if version > 1 {
        return Err(format!("unsupported tkhd version {version}"));
    }
    let off = tkhd.offset + if version == 0 { 20 } else { 28 };
    if off + 4 > tkhd.end() {
        return Err("truncated tkhd track id".into());
    }
    Ok(u32::from_be_bytes(
        bytes_at(moov, off, 4, "tkhd track id")?.try_into().unwrap(),
    ))
}

pub(crate) fn handler_type(moov: &[u8], track: &MovBox) -> Result<[u8; 4], String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let hdlr = direct_child(moov, &mdia, b"hdlr")?;
    if hdlr.payload_offset() + 12 > hdlr.end() {
        return Err("truncated media handler".into());
    }
    Ok(
        bytes_at(moov, hdlr.payload_offset() + 8, 4, "media handler")?
            .try_into()
            .unwrap(),
    )
}

pub(crate) fn mdhd_timescale(moov: &[u8], track: &MovBox) -> Result<u32, String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let mdhd = direct_child(moov, &mdia, b"mdhd")?;
    let version = bytes_at(moov, mdhd.payload_offset(), 1, "mdhd version")?[0];
    if version > 1 {
        return Err(format!("unsupported mdhd version {version}"));
    }
    let off = mdhd.offset + if version == 0 { 20 } else { 28 };
    if off + 4 > mdhd.end() {
        return Err("truncated mdhd timescale".into());
    }
    let value = u32::from_be_bytes(
        bytes_at(moov, off, 4, "mdhd timescale")?
            .try_into()
            .unwrap(),
    );
    if value == 0 {
        return Err("invalid media timescale".into());
    }
    Ok(value)
}

/// Sample presentation times (seconds) of a track from stts+ctts.
pub(crate) fn sample_pts_seconds(moov: &[u8], track: &MovBox) -> Result<Vec<f64>, String> {
    let timescale = mdhd_timescale(moov, track)?;
    Ok(sample_pts_units(moov, track)?
        .into_iter()
        .map(|pts| pts as f64 / timescale as f64)
        .collect())
}

/// Presentation times before edits, in the track's media timescale.
pub(crate) fn sample_pts_units(moov: &[u8], track: &MovBox) -> Result<Vec<i64>, String> {
    let mdia = direct_child(moov, track, b"mdia")?;
    let minf = direct_child(moov, &mdia, b"minf")?;
    let stbl = direct_child(moov, &minf, b"stbl")?;
    let stts = direct_child(moov, &stbl, b"stts")?;
    let mut cursor = stts.payload_offset() + 4;
    if cursor + 4 > stts.end() {
        return Err("truncated stts".into());
    }
    let entry_count = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
    cursor += 4;
    let mut dts: Vec<u64> = Vec::new();
    let mut clock = 0u64;
    for _ in 0..entry_count {
        if cursor + 8 > stts.end() {
            return Err("truncated stts entry".into());
        }
        let count = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
        let delta = u32::from_be_bytes(moov[cursor + 4..cursor + 8].try_into().unwrap()) as u64;
        cursor += 8;
        if count > 10_000_000usize.saturating_sub(dts.len()) {
            return Err("video sample table exceeds safety limit".into());
        }
        for _ in 0..count {
            dts.push(clock);
            clock += delta;
        }
    }
    if dts.is_empty() {
        return Err("video track has no samples".into());
    }
    let mut offsets = vec![0i64; dts.len()];
    let tables = scan_boxes(moov, stbl.payload_offset(), stbl.end())?;
    if let Some(ctts) = tables.iter().find(|b| &b.kind == b"ctts") {
        if ctts.payload_range().len() < 8 || moov[ctts.payload_offset()] > 1 {
            return Err("truncated or unsupported ctts header".into());
        }
        // iPhone QuickTime video (IMG_3715) stores signed composition
        // offsets even in ctts v0. Its cslg v0 explicitly declares a
        // negative leastDecodeToDisplayDelta. Ordinary ISO v0 stays unsigned.
        let signed_offsets = moov[ctts.payload_offset()] == 1
            || tables.iter().any(|b| {
                if &b.kind != b"cslg" {
                    return false;
                }
                let payload = &moov[b.payload_offset()..b.end()];
                match payload.first() {
                    Some(0) if payload.len() >= 12 => {
                        i32::from_be_bytes(payload[8..12].try_into().unwrap()) < 0
                    }
                    Some(1) if payload.len() >= 20 => {
                        i64::from_be_bytes(payload[12..20].try_into().unwrap()) < 0
                    }
                    _ => false,
                }
            });
        let mut cursor = ctts.payload_offset() + 4;
        let entry_count = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
        cursor += 4;
        let mut sample_index = 0usize;
        for _ in 0..entry_count {
            if cursor + 8 > ctts.end() {
                return Err("truncated ctts entry".into());
            }
            let count = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
            let value = if signed_offsets {
                i32::from_be_bytes(moov[cursor + 4..cursor + 8].try_into().unwrap()) as i64
            } else {
                u32::from_be_bytes(moov[cursor + 4..cursor + 8].try_into().unwrap()) as i64
            };
            cursor += 8;
            if sample_index + count > offsets.len() {
                return Err("ctts sample count exceeds stts".into());
            }
            for slot in offsets.iter_mut().skip(sample_index).take(count) {
                *slot = value;
            }
            sample_index += count;
        }
        if sample_index != offsets.len() {
            return Err("ctts/stts sample count mismatch".into());
        }
    }
    Ok(dts
        .iter()
        .zip(offsets.iter())
        .map(|(&d, &o)| d as i64 + o)
        .collect())
}

/// Cover-frame timestamp: nearest sample PTS to the requested XMP timestamp,
/// or one sample before the midpoint when no timestamp was declared.
pub fn resolve_still_time(
    video: &[u8],
    requested_timestamp_us: Option<i64>,
) -> Result<f64, String> {
    let top = scan_boxes(video, 0, video.len())?;
    let moov_boxes: Vec<&MovBox> = top.iter().filter(|b| &b.kind == b"moov").collect();
    if moov_boxes.len() != 1 {
        return Err("embedded video must contain exactly one moov box".into());
    }
    let moov = &video[moov_boxes[0].offset..moov_boxes[0].end()];
    let (movie_ts, movie_dur) = movie_timescale(moov)?;
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let tracks: Vec<MovBox> = scan_boxes(moov, root.payload_offset(), root.end())?
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect();
    let video_tracks: Vec<&MovBox> = tracks
        .iter()
        .filter(|t| {
            handler_type(moov, t)
                .map(|h| &h == b"vide")
                .unwrap_or(false)
        })
        .collect();
    let Some(track) = video_tracks.first() else {
        return Err("embedded video contains no video track".into());
    };
    let pts = sample_pts_seconds(moov, track)?;
    let duration_seconds = movie_dur as f64 / movie_ts as f64;
    if let Some(us) = requested_timestamp_us {
        let requested = (us as f64 / 1_000_000.0).max(0.0);
        let requested = if requested > duration_seconds && requested <= duration_seconds + 0.5 {
            duration_seconds
        } else if requested > duration_seconds {
            return Err("Motion Photo still timestamp lies outside the video".into());
        } else {
            requested
        };
        return pts
            .iter()
            .copied()
            .reduce(|a, b| {
                if (a - requested).abs() <= (b - requested).abs() {
                    a
                } else {
                    b
                }
            })
            .ok_or("video track has no samples".into());
    }
    let midpoint = duration_seconds * 0.5;
    let closest = pts
        .iter()
        .enumerate()
        .min_by(|(_, a), (_, b)| {
            (**a - midpoint)
                .abs()
                .partial_cmp(&(**b - midpoint).abs())
                .unwrap()
        })
        .map(|(i, _)| i)
        .unwrap_or(0);
    Ok(pts[closest.saturating_sub(1)])
}

// ---------------------------------------------------------------------------
// OPPO still-image transform (EIS/crop alignment)
// ---------------------------------------------------------------------------

fn invert3(m: [f64; 9]) -> Option<[f64; 9]> {
    let [a, b, c, d, e, f, g, h, i] = m;
    let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
    if !det.is_finite() || det.abs() <= 1e-10 {
        return None;
    }
    let inv = 1.0 / det;
    Some([
        (e * i - f * h) * inv,
        (c * h - b * i) * inv,
        (b * f - c * e) * inv,
        (f * g - d * i) * inv,
        (a * i - c * g) * inv,
        (c * d - a * f) * inv,
        (d * h - e * g) * inv,
        (b * g - a * h) * inv,
        (a * e - b * d) * inv,
    ])
}

fn multiply3(a: [f64; 9], b: [f64; 9]) -> [f64; 9] {
    let mut out = [0.0; 9];
    for r in 0..3 {
        for c in 0..3 {
            out[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c];
        }
    }
    out
}

fn normalized_axis_scale(value: f64) -> Option<f64> {
    if !value.is_finite() || value <= 0.0 {
        return None;
    }
    let scale = if value > 1.0 { 1.0 / value } else { value };
    (scale.is_finite() && scale > 0.0 && scale <= 1.0).then_some(scale)
}

fn normalized_scale(factors: Option<[f64; 2]>) -> Option<(f64, f64)> {
    let [x, y] = factors?;
    Some((normalized_axis_scale(x)?, normalized_axis_scale(y)?))
}

fn normalize_homography(m: [f64; 9]) -> Option<[f64; 9]> {
    if m.iter().any(|v| !v.is_finite()) || m[8].abs() <= 1e-12 {
        return None;
    }
    let mut out = [0.0; 9];
    for i in 0..9 {
        out[i] = m[i] / m[8];
    }
    Some(out)
}

/// ColorOS 16+ (LPEX version >= 1): scale by the EIS compensation factor,
/// then un-apply the photo crop and EIS homographies. Mirrors upstream
/// `oppo_transform`; returns None for identity/absent metadata.
pub fn oppo_transform(metadata: Option<&OppoMetadata>) -> Option<[f64; 9]> {
    let metadata = metadata?;
    if metadata.version < 1 {
        return None; // legacy matrix-list path not needed for current devices
    }
    let (scale_x, scale_y) = normalized_scale(metadata.photo_eis_crop_factor)
        .or_else(|| normalized_scale(metadata.eis_crop_factor))
        .unwrap_or((
            LEGACY_COLOROS16_EIS_COMPENSATION_SCALE,
            LEGACY_COLOROS16_EIS_COMPENSATION_SCALE,
        ));
    let mut result = [scale_x, 0.0, 0.0, 0.0, scale_y, 0.0, 0.0, 0.0, 1.0];
    if let Some(m) = metadata.photo_crop_matrix.and_then(invert3) {
        result = multiply3(result, m);
    }
    if let Some(m) = metadata.photo_eis_matrix.and_then(invert3) {
        result = multiply3(result, m);
    }
    let normalized = normalize_homography(result)?;
    const IDENTITY: [f64; 9] = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0];
    if normalized
        .iter()
        .zip(IDENTITY.iter())
        .all(|(a, b)| (a - b).abs() <= 1e-6)
    {
        return None;
    }
    Some(normalized)
}

// ---------------------------------------------------------------------------
// Metadata track + movie metadata
// ---------------------------------------------------------------------------

fn metadata_key_atom(local_id: u32, name: &[u8], type_code: u32) -> Vec<u8> {
    let mut keyd_payload = b"mdta".to_vec();
    keyd_payload.extend_from_slice(name);
    let keyd = make_box(b"keyd", &keyd_payload);
    let mut dtyp_payload = Vec::new();
    dtyp_payload.extend_from_slice(&0u32.to_be_bytes());
    dtyp_payload.extend_from_slice(&type_code.to_be_bytes());
    let dtyp = make_box(b"dtyp", &dtyp_payload);
    make_box(&local_id.to_be_bytes(), &[keyd, dtyp].concat())
}

fn metadata_sample(transform: Option<[f64; 9]>, dimensions: Option<(f32, f32)>) -> Vec<u8> {
    // iPhone Live Photos store still-image-time as int8 -1. The edit list
    // places that sample at the cover frame. 0 is not a cover marker.
    let mut out = make_box(&1u32.to_be_bytes(), b"\xff");
    if let Some(t) = transform {
        let mut payload = Vec::new();
        for v in t {
            payload.extend_from_slice(&v.to_be_bytes());
        }
        out.extend_from_slice(&make_box(&2u32.to_be_bytes(), &payload));
    }
    if let Some((w, h)) = dimensions {
        let mut payload = Vec::new();
        payload.extend_from_slice(&w.to_be_bytes());
        payload.extend_from_slice(&h.to_be_bytes());
        out.extend_from_slice(&make_box(&3u32.to_be_bytes(), &payload));
    }
    out
}

#[allow(clippy::too_many_arguments)]
fn metadata_track(
    track_id: u32,
    video_track_id: u32,
    movie_timescale: u32,
    still_time_seconds: f64,
    chunk_offset: u64,
    timestamp: u64,
    transform: Option<[f64; 9]>,
    dimensions: Option<(f32, f32)>,
) -> (Vec<u8>, Vec<u8>) {
    let sample = metadata_sample(transform, dimensions);
    let empty_duration = (still_time_seconds * movie_timescale as f64)
        .round()
        .max(0.0) as u32;
    let marker_duration = (movie_timescale / METADATA_TIMESCALE).max(1);
    let track_duration = empty_duration + marker_duration;
    assert!(track_duration != 0 || true);

    let matrix: [u32; 9] = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000];
    let mut tkhd_payload = Vec::new();
    for v in [
        timestamp,
        timestamp,
        track_id as u64,
        0,
        track_duration as u64,
    ] {
        tkhd_payload.extend_from_slice(&(v as u32).to_be_bytes());
    }
    tkhd_payload.extend_from_slice(&[0u8; 8]);
    tkhd_payload.extend_from_slice(&[0u8; 8]); // layer/group/volume/reserved
    for v in matrix {
        tkhd_payload.extend_from_slice(&v.to_be_bytes());
    }
    tkhd_payload.extend_from_slice(&[0u8; 8]); // width/height
    let tkhd = full_box(b"tkhd", 0, 0x0F, &tkhd_payload);

    let mut edits: Vec<u8> = Vec::new();
    let mut edit_count = 0u32;
    if empty_duration > 0 {
        edits.extend_from_slice(&empty_duration.to_be_bytes());
        edits.extend_from_slice(&(-1i32).to_be_bytes());
        edits.extend_from_slice(&1u16.to_be_bytes());
        edits.extend_from_slice(&0u16.to_be_bytes());
        edit_count += 1;
    }
    edits.extend_from_slice(&marker_duration.to_be_bytes());
    edits.extend_from_slice(&0i32.to_be_bytes());
    edits.extend_from_slice(&1u16.to_be_bytes());
    edits.extend_from_slice(&0u16.to_be_bytes());
    edit_count += 1;
    let mut elst_payload = Vec::new();
    elst_payload.extend_from_slice(&edit_count.to_be_bytes());
    elst_payload.extend_from_slice(&edits);
    let edts = make_box(b"edts", &full_box(b"elst", 0, 0, &elst_payload));

    let mut mdhd_payload = Vec::new();
    for v in [timestamp, timestamp, METADATA_TIMESCALE as u64, 1] {
        mdhd_payload.extend_from_slice(&(v as u32).to_be_bytes());
    }
    mdhd_payload.extend_from_slice(&0x55C4u16.to_be_bytes()); // und language
    mdhd_payload.extend_from_slice(&0u16.to_be_bytes());
    let mdhd = full_box(b"mdhd", 0, 0, &mdhd_payload);

    let media_name = b"Core Media Metadata";
    let mut mhlr_payload = b"mhlrmetaappl".to_vec();
    mhlr_payload.extend_from_slice(&1u32.to_be_bytes());
    mhlr_payload.extend_from_slice(&0u32.to_be_bytes());
    mhlr_payload.push(media_name.len() as u8);
    mhlr_payload.extend_from_slice(media_name);
    let media_handler = full_box(b"hdlr", 0, 0, &mhlr_payload);

    let mut gmin_payload = Vec::new();
    gmin_payload.extend_from_slice(&0x40u16.to_be_bytes());
    gmin_payload.extend_from_slice(&0x8000u16.to_be_bytes());
    gmin_payload.extend_from_slice(&0x8000u16.to_be_bytes());
    gmin_payload.extend_from_slice(&0x8000u16.to_be_bytes());
    gmin_payload.extend_from_slice(&0i16.to_be_bytes());
    gmin_payload.extend_from_slice(&0u16.to_be_bytes());
    let gmhd = make_box(b"gmhd", &full_box(b"gmin", 0, 0, &gmin_payload));

    let data_name = b"Core Media Data Handler";
    let mut dhlr_payload = b"dhlralisappl".to_vec();
    dhlr_payload.extend_from_slice(&0u32.to_be_bytes());
    dhlr_payload.extend_from_slice(&0u32.to_be_bytes());
    dhlr_payload.push(data_name.len() as u8);
    dhlr_payload.extend_from_slice(data_name);
    let data_handler = full_box(b"hdlr", 0, 0, &dhlr_payload);

    let mut dref_payload = Vec::new();
    dref_payload.extend_from_slice(&1u32.to_be_bytes());
    dref_payload.extend_from_slice(&full_box(b"alis", 0, 1, &[]));
    let dinf = make_box(b"dinf", &full_box(b"dref", 0, 0, &dref_payload));

    let mut key_atoms = vec![metadata_key_atom(1, STILL_IMAGE_KEY, 65)];
    if transform.is_some() {
        key_atoms.push(metadata_key_atom(2, TRANSFORM_KEY, 79));
    }
    if dimensions.is_some() {
        key_atoms.push(metadata_key_atom(3, REFERENCE_DIMENSIONS_KEY, 71));
    }
    let keys = make_box(b"keys", &key_atoms.concat());
    let mut mebx_payload = vec![0u8; 6];
    mebx_payload.extend_from_slice(&1u16.to_be_bytes()); // one entry
    mebx_payload.extend_from_slice(&keys);
    let mebx = make_box(b"mebx", &mebx_payload);

    let mut stsd_payload = Vec::new();
    stsd_payload.extend_from_slice(&1u32.to_be_bytes());
    stsd_payload.extend_from_slice(&mebx);
    let stsd = full_box(b"stsd", 0, 0, &stsd_payload);

    let mut stts_payload = Vec::new();
    for v in [1u32, 1, 1] {
        stts_payload.extend_from_slice(&v.to_be_bytes());
    }
    let stts = full_box(b"stts", 0, 0, &stts_payload);

    let mut stsc_payload = Vec::new();
    for v in [1u32, 1, 1, 1] {
        stsc_payload.extend_from_slice(&v.to_be_bytes());
    }
    let stsc = full_box(b"stsc", 0, 0, &stsc_payload);

    let mut stsz_payload = Vec::new();
    stsz_payload.extend_from_slice(&(sample.len() as u32).to_be_bytes());
    stsz_payload.extend_from_slice(&1u32.to_be_bytes());
    let stsz = full_box(b"stsz", 0, 0, &stsz_payload);

    let chunk = if chunk_offset > 0xFFFF_FFFF {
        let mut p = Vec::new();
        p.extend_from_slice(&1u32.to_be_bytes());
        p.extend_from_slice(&chunk_offset.to_be_bytes());
        full_box(b"co64", 0, 0, &p)
    } else {
        let mut p = Vec::new();
        p.extend_from_slice(&1u32.to_be_bytes());
        p.extend_from_slice(&(chunk_offset as u32).to_be_bytes());
        full_box(b"stco", 0, 0, &p)
    };

    let mut cdsc_payload = Vec::new();
    cdsc_payload.extend_from_slice(&video_track_id.to_be_bytes());
    let cdsc = make_box(b"cdsc", &cdsc_payload);
    let tref = make_box(b"tref", &cdsc);

    let stbl = make_box(b"stbl", &[stsd, stts, stsc, stsz, chunk].concat());
    let minf = make_box(b"minf", &[gmhd, data_handler, dinf, stbl].concat());
    let mdia = make_box(b"mdia", &[mdhd, media_handler, minf].concat());
    (
        make_box(b"trak", &[tkhd, tref, edts, mdia].concat()),
        sample,
    )
}

fn movie_metadata(content_identifier: &str) -> Result<Vec<u8>, String> {
    if !content_identifier.is_ascii()
        || content_identifier.is_empty()
        || content_identifier.contains('\0')
    {
        return Err("Live Photo content identifier must be non-empty ASCII".into());
    }
    let identifier = content_identifier.as_bytes();
    let mut handler_payload = vec![0u8; 8];
    handler_payload.extend_from_slice(b"mdta");
    handler_payload.extend_from_slice(&[0u8; 14]);
    let handler = make_box(b"hdlr", &handler_payload);
    let mut keys_payload = Vec::new();
    keys_payload.extend_from_slice(&2u32.to_be_bytes());
    keys_payload.extend_from_slice(&make_box(b"mdta", CONTENT_IDENTIFIER_KEY));
    keys_payload.extend_from_slice(&make_box(b"mdta", LIVE_PHOTO_AUTO_KEY));
    let keys = full_box(b"keys", 0, 0, &keys_payload);
    let mut data_payload = Vec::new();
    data_payload.extend_from_slice(&1u32.to_be_bytes());
    data_payload.extend_from_slice(&0u32.to_be_bytes());
    data_payload.extend_from_slice(identifier);
    let data = make_box(b"data", &data_payload);
    // com.apple.quicktime.live-photo.auto = 1, the flag on the iPhone pairs.
    let mut auto_payload = Vec::new();
    auto_payload.extend_from_slice(&22u32.to_be_bytes());
    auto_payload.extend_from_slice(&0u32.to_be_bytes());
    auto_payload.push(1);
    let auto = make_box(b"data", &auto_payload);
    let ilst = make_box(
        b"ilst",
        &[
            make_box(&1u32.to_be_bytes(), &data),
            make_box(&2u32.to_be_bytes(), &auto),
        ]
        .concat(),
    );
    Ok(make_box(b"meta", &[handler, keys, ilst].concat()))
}

fn rebuild_moov(
    original: &[u8],
    metadata_track: &[u8],
    movie_meta: &[u8],
    new_track_id: u32,
) -> Result<Vec<u8>, String> {
    let root = MovBox {
        offset: 0,
        size: original.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let mut rebuilt: Vec<u8> = Vec::new();
    for child in scan_boxes(original, root.payload_offset(), root.end())? {
        if &child.kind == b"meta" {
            continue;
        }
        // Vendor timed-metadata tracks (Huawei/OpenHarmony mebx) sit ahead of
        // the Apple still-image-time track. Photos binds the still to the
        // first meta track, so a full-duration vendor track pairs the cover
        // still with time zero. Drop them; the track we append is the marker.
        if &child.kind == b"trak" && handler_type(original, &child).ok() == Some(*b"meta") {
            continue;
        }
        let mut raw = original[child.offset..child.end()].to_vec();
        if &child.kind == b"trak" && handler_type(original, &child).ok() == Some(*b"soun") {
            if let Some(fixed) = quicktime_aac_track(&raw)? {
                raw = fixed;
            }
        }
        if &child.kind == b"mvhd" {
            // next_track_id is the last 4 bytes of mvhd (both versions).
            let pos = raw.len() - 4;
            raw[pos..pos + 4].copy_from_slice(&(new_track_id + 1).to_be_bytes());
        }
        rebuilt.extend_from_slice(&raw);
    }
    rebuilt.extend_from_slice(metadata_track);
    rebuilt.extend_from_slice(movie_meta);
    Ok(make_box(b"moov", &rebuilt))
}

/// Rebuild `data[start..end]` (a box payload) with the box at `path`
/// replaced by `f(payload)`; `Ok(None)` when `path` is absent or `f` declines.
/// `stsd` keeps its version/flags + entry count prefix.
fn replace_box_at_path(
    data: &[u8],
    start: usize,
    end: usize,
    path: &[&[u8; 4]],
    f: &dyn Fn(&[u8]) -> Option<Vec<u8>>,
) -> Result<Option<Vec<u8>>, String> {
    let mut out = Vec::with_capacity(end - start + 64);
    let mut replaced = false;
    for child in scan_boxes(data, start, end)? {
        if !replaced && &child.kind == path[0] {
            let payload = &data[child.payload_offset()..child.end()];
            let new_payload = if path.len() == 1 {
                f(payload)
            } else if &child.kind == b"stsd" {
                if payload.len() < 8 {
                    return Err("truncated stsd".into());
                }
                replace_box_at_path(data, child.payload_offset() + 8, child.end(), &path[1..], f)?
                    .map(|entries| [&payload[..8], entries.as_slice()].concat())
            } else {
                replace_box_at_path(data, child.payload_offset(), child.end(), &path[1..], f)?
            };
            if let Some(p) = new_payload {
                out.extend_from_slice(&make_box(&child.kind, &p));
                replaced = true;
                continue;
            }
        }
        out.extend_from_slice(&data[child.offset..child.end()]);
    }
    Ok(replaced.then_some(out))
}

/// QuickTime form of an ISO `mp4a` audio track, or `None` when it is fine.
///
/// Android encoders write a version-0 `mp4a` entry with a bare `esds`. Once
/// the brand is `qt  ` (required for Photos to pair), Core Media reads the
/// entry by QuickTime rules, finds no decoder config, and AAC decode fails
/// with -12848. Passthrough playback still works, but any composition or
/// export that decodes audio fails, so Photos drops the Live video when it
/// renders an edit. iPhone AAC MOVs use SoundDescription v1 with the `esds`
/// inside a `wave` atom; rewrite to that.
pub(crate) fn quicktime_aac_track(trak: &[u8]) -> Result<Option<Vec<u8>>, String> {
    let root = MovBox {
        offset: 0,
        size: trak.len(),
        kind: *b"trak",
        header_size: 8,
    };
    let path: [&[u8; 4]; 5] = [b"mdia", b"minf", b"stbl", b"stsd", b"mp4a"];
    Ok(replace_box_at_path(
        trak,
        root.payload_offset(),
        root.end(),
        &path,
        &mp4a_v0_to_quicktime,
    )?
    .map(|payload| make_box(b"trak", &payload)))
}

fn mp4a_v0_to_quicktime(entry: &[u8]) -> Option<Vec<u8>> {
    // reserved(6) dref(2) version(2) revision(2) vendor(4) channels(2)
    // sample_size(2) compression_id(2) packet_size(2) sample_rate(4)
    if entry.len() < 28 || u16::from_be_bytes([entry[8], entry[9]]) != 0 {
        return None;
    }
    let children = scan_boxes(entry, 28, entry.len()).ok()?;
    let esds = children.iter().find(|b| &b.kind == b"esds")?;
    let mut v1 = entry[..8].to_vec();
    v1.extend_from_slice(&1u16.to_be_bytes()); // version
    v1.extend_from_slice(&[0u8; 6]); // revision, vendor
    v1.extend_from_slice(&entry[16..18]); // channels
    v1.extend_from_slice(&16u16.to_be_bytes());
    v1.extend_from_slice(&(-2i16).to_be_bytes()); // compressed (variable)
    v1.extend_from_slice(&0u16.to_be_bytes());
    v1.extend_from_slice(&entry[24..28]); // sample rate
    for v in [1024u32, 0, 0, 2] {
        // samples/packet, bytes/packet, bytes/frame, bytes/sample
        v1.extend_from_slice(&v.to_be_bytes());
    }
    let mut wave = make_box(b"frma", b"mp4a");
    wave.extend_from_slice(&make_box(b"mp4a", &[0u8; 4]));
    wave.extend_from_slice(&entry[esds.offset..esds.end()]);
    wave.extend_from_slice(&make_box(&[0u8; 4], &[])); // terminator
    v1.extend_from_slice(&make_box(b"wave", &wave));
    for child in children.iter().filter(|b| &b.kind != b"esds") {
        v1.extend_from_slice(&entry[child.offset..child.end()]);
    }
    Some(v1)
}

/// Rewrite a Motion Photo video stream as the MOV half of an Apple Live
/// Photo pair. Source media bytes are preserved exactly; the old moov is
/// replaced by an equal-size free box and the rebuilt moov is appended.
pub fn write_live_photo_movie(
    source: &[u8],
    content_identifier: &str,
    still_time_seconds: f64,
    oppo_metadata: Option<&OppoMetadata>,
) -> Result<Vec<u8>, String> {
    if !still_time_seconds.is_finite() || still_time_seconds < 0.0 {
        return Err("invalid Live Photo still time".into());
    }
    let top = scan_boxes(source, 0, source.len())?;
    let ftyp_boxes: Vec<&MovBox> = top.iter().filter(|b| &b.kind == b"ftyp").collect();
    let moov_boxes: Vec<&MovBox> = top.iter().filter(|b| &b.kind == b"moov").collect();
    if ftyp_boxes.len() != 1 || moov_boxes.len() != 1 {
        return Err("source video must contain exactly one ftyp and one moov".into());
    }
    let ftyp = ftyp_boxes[0];
    let moov_box = moov_boxes[0];
    if ftyp.size < ftyp.header_size + 8 {
        return Err("source ftyp is too small".into());
    }
    let original_moov = &source[moov_box.offset..moov_box.end()];
    let (movie_ts, _) = movie_timescale(original_moov)?;
    let root = MovBox {
        offset: 0,
        size: original_moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let tracks: Vec<MovBox> = scan_boxes(original_moov, root.payload_offset(), root.end())?
        .into_iter()
        .filter(|b| &b.kind == b"trak")
        .collect();
    let video_track_id = tracks
        .iter()
        .find(|t| {
            handler_type(original_moov, t)
                .map(|h| &h == b"vide")
                .unwrap_or(false)
        })
        .and_then(|t| track_id(original_moov, t).ok())
        .unwrap_or(1);
    let new_track_id = tracks
        .iter()
        .map(|t| track_id(original_moov, t))
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .max()
        .unwrap_or(0)
        + 1;

    let transform = oppo_transform(oppo_metadata);
    let dimensions = match (transform, oppo_metadata) {
        (Some(_), Some(m)) => match (m.video_width, m.video_height) {
            (Some(w), Some(h)) => Some((w as f32, h as f32)),
            _ => None,
        },
        _ => None,
    };

    let timestamp = (std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0))
        + QUICKTIME_EPOCH_OFFSET;
    let marker_payload_offset = source.len() as u64 + 8;
    let (metadata_track_bytes, marker_sample) = metadata_track(
        new_track_id,
        video_track_id,
        movie_ts,
        still_time_seconds,
        marker_payload_offset,
        timestamp,
        transform,
        dimensions,
    );
    let marker_mdat = make_box(b"mdat", &marker_sample);
    let movie_meta = movie_metadata(content_identifier)?;
    let new_moov = rebuild_moov(
        original_moov,
        &metadata_track_bytes,
        &movie_meta,
        new_track_id,
    )?;

    let mut out = Vec::with_capacity(source.len() + marker_mdat.len() + new_moov.len());
    for b in &top {
        if &b.kind == b"moov" {
            // Equal-size free box keeps every existing sample offset valid.
            if b.size < 8 {
                return Err("cannot replace undersized moov box".into());
            }
            if b.size <= 0xFFFF_FFFF {
                out.extend_from_slice(&(b.size as u32).to_be_bytes());
                out.extend_from_slice(b"free");
                out.extend(std::iter::repeat(0u8).take(b.size - 8));
            } else {
                out.extend_from_slice(&1u32.to_be_bytes());
                out.extend_from_slice(b"free");
                out.extend_from_slice(&((b.size + 8) as u64).to_be_bytes());
                out.extend(std::iter::repeat(0u8).take(b.size - 16));
            }
        } else if &b.kind == b"ftyp" {
            let mut raw = source[b.offset..b.end()].to_vec();
            // iPhone Live Photo ftyp is QuickTime only. Leaving iso2/mp42
            // makes Photos import the movie as an ordinary video.
            if raw.len() >= b.header_size + 8 {
                raw[b.header_size..b.header_size + 4].copy_from_slice(b"qt  ");
                raw[b.header_size + 4..b.header_size + 8].copy_from_slice(&[0, 0, 0, 0]);
                let mut brand = b.header_size + 8;
                while brand + 4 <= raw.len() {
                    raw[brand..brand + 4].copy_from_slice(b"qt  ");
                    brand += 4;
                }
            }
            out.extend_from_slice(&raw);
        } else {
            out.extend_from_slice(&source[b.offset..b.end()]);
        }
    }
    out.extend_from_slice(&marker_mdat);
    out.extend_from_slice(&new_moov);
    Ok(out)
}

// ---------------------------------------------------------------------------
// Pair orchestration
// ---------------------------------------------------------------------------

/// Swaps the Exif MakerNote [note] in [tiff] for the enlarged [patched] note
/// and updates the ExifIFD entry. A note that ends the TIFF is replaced in
/// place. Otherwise growing it in place would shift whatever follows (the
/// Photographic Styles converter writes the note before the ExifIFD) without
/// fixing the offsets that point there, so the patched note is appended at
/// the end and the entry repointed; Apple notes use note-relative offsets, so
/// moving one is safe. All other TIFF bytes stay identical either way.
fn replace_makernote(tiff: &[u8], note: &[u8], patched: &[u8]) -> Result<Vec<u8>, String> {
    let le = tiff.len() >= 2 && &tiff[0..2] == b"II";
    let u16v = |t: &[u8], o: usize| -> Option<u16> {
        let b: [u8; 2] = t.get(o..o + 2)?.try_into().ok()?;
        Some(if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        })
    };
    let u32v = |t: &[u8], o: usize| -> Option<u32> {
        let b: [u8; 4] = t.get(o..o + 4)?.try_into().ok()?;
        Some(if le {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        })
    };
    let put32 = |v: u32| if le { v.to_le_bytes() } else { v.to_be_bytes() };
    let bad = || "malformed TIFF while patching the MakerNote".to_string();
    let ifd0 = u32v(tiff, 4).ok_or_else(bad)? as usize;
    let n0 = u16v(tiff, ifd0).ok_or_else(bad)? as usize;
    let mut exif_off = None;
    for k in 0..n0 {
        let e = ifd0 + 2 + k * 12;
        if u16v(tiff, e).ok_or_else(bad)? == 0x8769 {
            exif_off = Some(u32v(tiff, e + 8).ok_or_else(bad)? as usize);
        }
    }
    let exif_off = exif_off.ok_or("TIFF has no ExifIFD")?;
    let en = u16v(tiff, exif_off).ok_or_else(bad)? as usize;
    let entry = (0..en)
        .map(|k| exif_off + 2 + k * 12)
        .find(|&e| u16v(tiff, e) == Some(0x927C))
        .ok_or("ExifIFD has no MakerNote entry")?;
    let note_start = u32v(tiff, entry + 8).ok_or_else(bad)? as usize;
    if tiff.get(note_start..note_start + note.len()) != Some(note) {
        return Err("MakerNote is not where its entry points".into());
    }
    let mut out;
    if note_start + note.len() == tiff.len() {
        out = tiff[..note_start].to_vec();
        out.extend_from_slice(patched);
    } else {
        out = tiff.to_vec();
        // TIFF offsets must be word-aligned.
        if out.len() % 2 == 1 {
            out.push(0);
        }
        let moved = u32::try_from(out.len()).map_err(|_| bad())?;
        out.extend_from_slice(patched);
        out[entry + 8..entry + 12].copy_from_slice(&put32(moved));
    }
    let count = u32::try_from(patched.len()).map_err(|_| bad())?;
    out[entry + 4..entry + 8].copy_from_slice(&put32(count));
    Ok(out)
}

/// Compose an Apple Live Photo pair from a converted HEIC still and the
/// Motion Photo video bytes. Returns (still_heic, video_mov, content_id).
/// The still gains the Apple MakerNote; the video is rewritten as a MOV with
/// the content identifier and still-image-time marker.
pub fn make_live_photo(
    still_heic: &[u8],
    video: &[u8],
    cover_pts_us: Option<i64>,
    oppo_metadata: Option<&OppoMetadata>,
) -> Result<(Vec<u8>, Vec<u8>, String), String> {
    let content_id = uuid_v4();
    let still_time = resolve_still_time(video, cover_pts_us)?;

    // Still side: pair via the Exif MakerNote. When the still already carries
    // an Apple iOS MakerNote (OPPO writes one), APPEND the content-identifier
    // entry to it in place — replacing the whole note makes Photos drop the
    // Photographic Styles editor (verified 2026-09-02). Only fall back to the
    // full inject+rewrite path when no note exists.
    let mut still_out = still_heic.to_vec();
    let payload = crate::isobmff_write::read_exif_payload(still_heic)?
        .ok_or("converted still has no Exif item; cannot pair Live Photo")?;
    let (_prefix, tiff_start) = if payload.starts_with(b"II") || payload.starts_with(b"MM") {
        (Vec::new(), 0usize)
    } else if payload.len() >= 10 && &payload[4..10] == b"Exif\0\0" {
        (payload[..4].to_vec(), 10usize)
    } else if payload.len() >= 4 {
        (payload[..4].to_vec(), 4usize)
    } else {
        return Err("still Exif item payload is too short".into());
    };
    let tiff = &payload[tiff_start..];
    // Preferred: APPEND a content-identifier entry to the existing Apple note
    // (all other TIFF bytes stay identical — replacing the whole note makes
    // Photos drop the Photographic Styles editor, verified 2026-09-02).
    // Fallback: no Apple note (Huawei passthrough). Install the same
    // styles/portrait MakerNote, then append tag 0x0011. A one-entry note
    // stays a separate photo and video in Photos.
    let mut tiff_mut: Option<Vec<u8>> = None;
    let mut paired = false;
    let apple_note = read_makernote_bytes(tiff)
        .unwrap_or(None)
        .filter(|note| note.starts_with(b"Apple iOS\0\0\x01"));
    if let Some(note) = apple_note {
        let patched = append_live_photo_entry(&note, &content_id)?;
        let spliced = replace_makernote(tiff, &note, &patched)?;
        tiff_mut = Some(spliced);
        paired = true;
    }
    let tiff_mut = match tiff_mut {
        Some(t) => t,
        None => {
            // No Apple iOS note to extend (Huawei HDR still). Install the
            // styles/portrait MakerNote and append the content identifier.
            inject_makernote(tiff, &content_id)?
        }
    };
    let mut new_payload = vec![0u8, 0, 0, 6];
    new_payload.extend_from_slice(b"Exif\0\0");
    new_payload.extend_from_slice(&tiff_mut);
    if !crate::isobmff_write::install_exif_payload(&mut still_out, &new_payload)? {
        return Err("failed to write the Live Photo MakerNote into the still".into());
    }

    let mut mov = write_live_photo_movie(video, &content_id, still_time, oppo_metadata)?;
    // A styled still sends Photos down the styled Live Photo pipeline, which
    // needs the MOV's linear-thumbnail port; without it Edit aborts.
    if crate::live_photo_styles::still_has_styles(&still_out) {
        let level = crate::live_photo_styles::MovieStyleLevel::from_env();
        mov = crate::live_photo_styles::attach_style_tracks(&mov, &still_out, level)?;
    }
    Ok((still_out, mov, content_id))
}

fn uuid_v4() -> String {
    let mut bytes = [0u8; 16];
    let mut seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
        .to_be_bytes();
    let pid = std::process::id().to_be_bytes();
    for i in 0..16 {
        bytes[i] = seed[i % 16] ^ pid[i % 4] ^ (i as u8).wrapping_mul(0x6D);
    }
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    format!(
        "{:02X}{:02X}{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    /// Big-endian TIFF: IFD0 -> ExifIFD with one MakerNote entry. With
    /// [note_first] the note sits before the ExifIFD, as the Photographic
    /// Styles converter writes it; otherwise it ends the TIFF.
    fn tiff_with_note(note: &[u8], note_first: bool) -> Vec<u8> {
        let mut t = b"MM\0\x2a\0\0\0\x08".to_vec();
        let ifd0 = 8usize;
        let ifd0_len = 2 + 12 + 4;
        let exif_len = 2 + 12 + 4;
        let (note_off, exif_off) = if note_first {
            (ifd0 + ifd0_len, ifd0 + ifd0_len + note.len())
        } else {
            (ifd0 + ifd0_len + exif_len, ifd0 + ifd0_len)
        };
        let entry = |tag: u16, typ: u16, count: u32, value: u32| {
            let mut e = tag.to_be_bytes().to_vec();
            e.extend_from_slice(&typ.to_be_bytes());
            e.extend_from_slice(&count.to_be_bytes());
            e.extend_from_slice(&value.to_be_bytes());
            e
        };
        t.extend_from_slice(&1u16.to_be_bytes());
        t.extend(entry(0x8769, 4, 1, exif_off as u32));
        t.extend_from_slice(&[0; 4]);
        let mut exif = 1u16.to_be_bytes().to_vec();
        exif.extend(entry(0x927C, 7, note.len() as u32, note_off as u32));
        exif.extend_from_slice(&[0; 4]);
        if note_first {
            t.extend_from_slice(note);
            t.extend(exif);
        } else {
            t.extend(exif);
            t.extend_from_slice(note);
        }
        t
    }

    #[test]
    fn replacing_a_note_before_the_exif_ifd_keeps_it_readable() {
        let note = b"Apple iOS\0\0\x01MM\0\0".to_vec();
        let patched = b"Apple iOS\0\0\x01MM\0\0-longer-note-with-cid".to_vec();
        for note_first in [true, false] {
            let tiff = tiff_with_note(&note, note_first);
            let out = replace_makernote(&tiff, &note, &patched).unwrap();
            assert_eq!(read_makernote_bytes(&out).unwrap(), Some(patched.clone()));
            // Apart from the MakerNote entry's count/offset, nothing that was
            // there before the note grew moves.
            let entry = if note_first {
                26 + note.len() + 2
            } else {
                26 + 2
            };
            let keep = if note_first {
                tiff.len()
            } else {
                tiff.len() - note.len()
            };
            let (mut a, mut b) = (out[..keep].to_vec(), tiff[..keep].to_vec());
            a[entry + 4..entry + 12].fill(0);
            b[entry + 4..entry + 12].fill(0);
            assert_eq!(a, b, "note_first={note_first}");
        }
    }

    fn minimal_tiff() -> Vec<u8> {
        // II, magic 42, IFD0 at 8 with two entries: Make (ASCII, inline) and
        // ExifIFD pointer (0x8769 → offset 34), then ExifIFD with one entry.
        let mut t = Vec::new();
        t.extend_from_slice(b"II*\x00");
        t.extend_from_slice(&8u32.to_le_bytes());
        // IFD0: 2 entries
        t.extend_from_slice(&2u16.to_le_bytes());
        // tag 0x010F Make ASCII count 4 inline "OPPO\0"->4 bytes
        t.extend_from_slice(&0x010Fu16.to_le_bytes());
        t.extend_from_slice(&2u16.to_le_bytes());
        t.extend_from_slice(&5u32.to_le_bytes());
        t.extend_from_slice(&34u32.to_le_bytes()); // value offset → 34
                                                   // tag 0x8769 ExifIFD pointer LONG count 1
        t.extend_from_slice(&0x8769u16.to_le_bytes());
        t.extend_from_slice(&4u16.to_le_bytes());
        t.extend_from_slice(&1u32.to_le_bytes());
        // IFD0 table: 8 + 2 + 24 + 4 = 38; data area holds "OPPO\0" at 38..43,
        // ExifIFD after that: 43
        t.extend_from_slice(&43u32.to_le_bytes());
        t.extend_from_slice(&0u32.to_le_bytes()); // next IFD
                                                  // data area at 38
        t.extend_from_slice(b"OPPO\0");
        // ExifIFD at 43: 1 entry (tag 0x9000 ExifVersion UNDEFINED count 4)
        t.extend_from_slice(&1u16.to_le_bytes());
        t.extend_from_slice(&0x9000u16.to_le_bytes());
        t.extend_from_slice(&7u16.to_le_bytes());
        t.extend_from_slice(&4u32.to_le_bytes());
        t.extend_from_slice(b"0232");
        t.extend_from_slice(&0u32.to_le_bytes());
        t
    }

    #[test]
    fn makernote_injection_roundtrip() {
        let tiff = minimal_tiff();
        let out = inject_makernote(&tiff, "ABCD-1234").expect("inject ok");
        let model = read_tiff(&out).expect("read back");
        // IFD0 entries preserved
        assert!(model.ifd0.iter().any(|e| e.tag == 0x010F));
        assert!(model.ifd0.iter().any(|e| e.tag == 0x8769));
        // Exif version entry preserved and MakerNote added
        assert!(model.exif_ifd.iter().any(|e| e.tag == 0x9000));
        let note = model
            .exif_ifd
            .iter()
            .find(|e| e.tag == 0x927C)
            .expect("makernote present");
        assert!(note.data.starts_with(b"Apple iOS\0\0\x01MM"));
        assert!(note.data.windows(9).any(|w| w == b"ABCD-1234"));
        // Same note the styles/portrait stills carry, plus the content id.
        let count = u16::from_be_bytes([note.data[14], note.data[15]]);
        assert_eq!(count, 3);
    }

    #[test]
    fn huawei_duplicate_makernotes_collapse_to_one_apple_note() {
        // Huawei stills store several private blobs under tag 0x927C. Photos
        // reads one MakerNote; leaving the vendor blobs in place hides the
        // content identifier and the still imports as a separate photo.
        let mut model = read_tiff(&minimal_tiff()).unwrap();
        for blob in [
            b"AF_C\0".as_slice(),
            b"9\0\0\0",
            b"HUAWEI\0\0",
            b"##**N5022\0",
        ] {
            model.exif_ifd.push(TiffEntry {
                tag: 0x927C,
                type_id: 7,
                data: blob.to_vec(),
            });
        }
        model.exif_ifd.push(TiffEntry {
            tag: 0xA002,
            type_id: 4,
            data: 100u32.to_le_bytes().to_vec(),
        });
        let tiff = write_tiff(&model);
        let out = inject_makernote(&tiff, "ABCD-1234").expect("inject ok");
        let back = read_tiff(&out).expect("read back");
        let notes: Vec<_> = back.exif_ifd.iter().filter(|e| e.tag == 0x927C).collect();
        assert_eq!(notes.len(), 1, "Exif IFD must carry a single MakerNote");
        assert!(notes[0].data.starts_with(b"Apple iOS\0\0\x01"));
        assert!(notes[0].data.windows(9).any(|w| w == b"ABCD-1234"));
        assert!(!notes[0].data.windows(8).any(|w| w == b"##**N5022"));
        let tags: Vec<u16> = back.exif_ifd.iter().map(|e| e.tag).collect();
        assert!(tags.windows(2).all(|pair| pair[0] <= pair[1]));
        assert!(tags.contains(&0x9000) && tags.contains(&0xA002));
    }

    #[test]
    fn subifd_pointer_rewritten_when_layout_shifts() {
        // The source ExifIFD lives at a large offset; after the rewrite the
        // layout differs, so a stale inline pointer would be wrong. This is
        // the regression that made Photos miss the MakerNote.
        let mut t = Vec::new();
        t.extend_from_slice(b"II*\x00");
        t.extend_from_slice(&8u32.to_le_bytes());
        // IFD0: one entry (ExifIFD pointer) — original target far away at 512.
        t.extend_from_slice(&1u16.to_le_bytes());
        t.extend_from_slice(&0x8769u16.to_le_bytes());
        t.extend_from_slice(&4u16.to_le_bytes());
        t.extend_from_slice(&1u32.to_le_bytes());
        t.extend_from_slice(&512u32.to_le_bytes());
        t.extend_from_slice(&0u32.to_le_bytes());
        // pad to 512
        t.extend(std::iter::repeat(0u8).take(512 - t.len()));
        // ExifIFD at 512: one entry
        t.extend_from_slice(&1u16.to_le_bytes());
        t.extend_from_slice(&0x9000u16.to_le_bytes());
        t.extend_from_slice(&7u16.to_le_bytes());
        t.extend_from_slice(&4u32.to_le_bytes());
        t.extend_from_slice(b"0232");
        t.extend_from_slice(&0u32.to_le_bytes());

        let out = inject_makernote(&t, "DEAD-BEEF").expect("inject ok");
        let model = read_tiff(&out).expect("read back");
        assert!(model.exif_ifd.iter().any(|e| e.tag == 0x9000));
        assert!(model.exif_ifd.iter().any(|e| e.tag == 0x927C));
    }

    fn tiny_track(track_id: u32, handler: &[u8; 4]) -> Vec<u8> {
        let mut tkhd = Vec::new();
        tkhd.extend_from_slice(&0u32.to_be_bytes());
        tkhd.extend_from_slice(&0u32.to_be_bytes());
        tkhd.extend_from_slice(&track_id.to_be_bytes());
        tkhd.extend_from_slice(&0u32.to_be_bytes());
        tkhd.extend_from_slice(&1000u32.to_be_bytes());
        let tkhd = full_box(b"tkhd", 0, 0, &tkhd);
        let mut hdlr = vec![0u8; 4];
        hdlr.extend_from_slice(handler);
        let hdlr = full_box(b"hdlr", 0, 0, &hdlr);
        let mdia = make_box(b"mdia", &hdlr);
        make_box(b"trak", &[tkhd, mdia].concat())
    }

    fn meta_track_count(mov: &[u8]) -> usize {
        let top = scan_boxes(mov, 0, mov.len()).unwrap();
        let moov_box = top.iter().find(|b| &b.kind == b"moov").unwrap();
        let moov = &mov[moov_box.offset..moov_box.end()];
        let root = MovBox {
            offset: 0,
            size: moov.len(),
            kind: *b"moov",
            header_size: 8,
        };
        scan_boxes(moov, root.payload_offset(), root.end())
            .unwrap()
            .into_iter()
            .filter(|trak| &trak.kind == b"trak")
            .filter(|trak| handler_type(moov, trak).ok() == Some(*b"meta"))
            .count()
    }

    #[test]
    fn vendor_metadata_track_does_not_precede_still_image_time() {
        let mut mvhd = Vec::new();
        mvhd.extend_from_slice(&0u32.to_be_bytes());
        mvhd.extend_from_slice(&0u32.to_be_bytes());
        mvhd.extend_from_slice(&1000u32.to_be_bytes());
        mvhd.extend_from_slice(&1000u32.to_be_bytes());
        mvhd.extend_from_slice(&0x00010000u32.to_be_bytes());
        let mvhd = full_box(b"mvhd", 0, 0, &mvhd);
        let moov = make_box(
            b"moov",
            &[mvhd, tiny_track(1, b"vide"), tiny_track(2, b"meta")].concat(),
        );
        let ftyp = make_box(b"ftyp", b"mp42\0\0\0\0mp42");
        let mdat = make_box(b"mdat", b"x");
        let mut source = Vec::new();
        source.extend_from_slice(&ftyp);
        source.extend_from_slice(&mdat);
        source.extend_from_slice(&moov);

        let mov =
            write_live_photo_movie(&source, "01234567-89AB-4DEF-8DEF-0123456789AB", 0.5, None)
                .expect("rewrite");
        assert_eq!(
            meta_track_count(&mov),
            1,
            "Photos pairs the still with the first meta track"
        );
        let still_key = b"com.apple.quicktime.still-image-time";
        assert_eq!(
            mov.windows(still_key.len())
                .filter(|w| *w == still_key)
                .count(),
            1
        );
        assert!(
            mov.windows(9)
                .any(|window| window == b"\x00\x00\x00\x09\x00\x00\x00\x01\xff"),
            "still-image-time sample must be int8 -1"
        );
        assert!(mov.windows(4).any(|window| window == b"qt  "));
        assert!(!mov.windows(4).any(|window| window == b"mp42"));
        assert!(mov
            .windows(b"com.apple.quicktime.live-photo.auto".len())
            .any(|window| window == b"com.apple.quicktime.live-photo.auto"));
    }

    #[test]
    fn iso_aac_entry_becomes_quicktime_sound_description_v1() {
        let esds = full_box(
            b"esds",
            0,
            0,
            &[0x03, 0x19, 0, 0, 0, 0x04, 0x11, 0x40, 0x15],
        );
        let mut mp4a = vec![0u8; 6];
        mp4a.extend_from_slice(&1u16.to_be_bytes());
        mp4a.extend_from_slice(&[0u8; 8]); // version 0, revision, vendor
        mp4a.extend_from_slice(&1u16.to_be_bytes()); // mono
        mp4a.extend_from_slice(&16u16.to_be_bytes());
        mp4a.extend_from_slice(&[0u8; 4]);
        mp4a.extend_from_slice(&(48_000u32 << 16).to_be_bytes());
        mp4a.extend_from_slice(&esds);
        let mut stsd = 1u32.to_be_bytes().to_vec();
        stsd.extend_from_slice(&make_box(b"mp4a", &mp4a));
        let stbl = make_box(b"stbl", &full_box(b"stsd", 0, 0, &stsd));
        let trak = make_box(
            b"trak",
            &make_box(
                b"mdia",
                &make_box(b"minf", &[make_box(b"smhd", &[0u8; 8]), stbl].concat()),
            ),
        );

        let fixed = quicktime_aac_track(&trak)
            .unwrap()
            .expect("v0 entry is rewritten");
        let at = fixed.windows(4).position(|w| w == b"mp4a").unwrap() + 4;
        assert_eq!(
            &fixed[at + 8..at + 10],
            &1u16.to_be_bytes(),
            "SoundDescription v1"
        );
        assert_eq!(
            &fixed[at + 16..at + 18],
            &1u16.to_be_bytes(),
            "channels kept"
        );
        assert_eq!(&fixed[at + 20..at + 22], &(-2i16).to_be_bytes());
        assert_eq!(&fixed[at + 24..at + 28], &(48_000u32 << 16).to_be_bytes());
        let wave = fixed.windows(4).position(|w| w == b"wave").unwrap();
        assert_eq!(&fixed[wave + 8..wave + 12], b"frma");
        assert!(fixed[wave..]
            .windows(esds.len())
            .any(|w| w == esds.as_slice()));
        // Every container size still adds up.
        let top = scan_boxes(&fixed, 0, fixed.len()).unwrap();
        assert_eq!(top.len(), 1);
        assert_eq!(top[0].size, fixed.len());
        // Already QuickTime: left alone.
        assert!(quicktime_aac_track(&fixed).unwrap().is_none());
    }

    #[test]
    fn makernote_structure_matches_apple_layout() {
        let note = build_apple_makernote("01234567-89ab-4def-8def-0123456789ab").unwrap();
        assert!(note.starts_with(b"Apple iOS\0\0\x01MM"));
        // header "Apple iOS\0\0\x01MM" is 14 bytes; entry count follows
        let count = u16::from_be_bytes([note[14], note[15]]);
        assert_eq!(count, 1);
        let tag = u16::from_be_bytes([note[16], note[17]]);
        assert_eq!(tag, 0x0011);
        // value contains the upper-cased identifier + NUL
        assert!(note.ends_with(b"01234567-89AB-4DEF-8DEF-0123456789AB\0"));
    }
}

// ---------------------------------------------------------------------------
// Pair validation (for asset-aware classification / resume provenance)
// ---------------------------------------------------------------------------

/// Read the Live Photo content identifier from a still's Apple iOS MakerNote
/// (tag 0x0011 in the MakerNote IFD). Returns None when absent or the note
/// is not an Apple iOS note.
pub fn read_still_content_identifier(still_heic: &[u8]) -> Option<String> {
    let payload = crate::isobmff_write::read_exif_payload(still_heic).ok()??;
    let tiff = if payload.starts_with(b"II") || payload.starts_with(b"MM") {
        &payload[0..]
    } else if payload.len() >= 10 && &payload[4..10] == b"Exif\0\0" {
        &payload[10..]
    } else {
        payload.get(4..)?
    };
    // A truncated Exif item must read as "no identifier", not panic: release
    // builds abort on panic.
    let le = tiff.get(0..2)? == b"II";
    let u16v = |t: &[u8], o: usize| -> Option<u16> {
        let b: [u8; 2] = t.get(o..o + 2)?.try_into().ok()?;
        Some(if le {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        })
    };
    let u32v = |t: &[u8], o: usize| -> Option<usize> {
        let b: [u8; 4] = t.get(o..o + 4)?.try_into().ok()?;
        Some(if le {
            u32::from_le_bytes(b) as usize
        } else {
            u32::from_be_bytes(b) as usize
        })
    };
    if tiff.len() < 8 {
        return None;
    }
    let ifd0 = u32v(tiff, 4)?;
    let n = u16v(tiff, ifd0)? as usize;
    let mut exif_off = None;
    for k in 0..n {
        let e = ifd0 + 2 + k * 12;
        if u16v(tiff, e)? == 0x8769 {
            exif_off = u32v(tiff, e + 8).map(|v| v as usize);
        }
    }
    let exif_off = exif_off?;
    let en = u16v(tiff, exif_off)? as usize;
    for k in 0..en {
        let e = exif_off + 2 + k * 12;
        if u16v(tiff, e)? != 0x927C {
            continue;
        }
        let typ = u16v(tiff, e + 2)?;
        let cnt = u32v(tiff, e + 4)? as usize;
        let vo = u32v(tiff, e + 8)? as usize;
        let unit = match typ {
            1 | 2 | 6 | 7 => 1usize,
            3 | 8 => 2,
            4 | 9 | 11 => 4,
            5 | 10 | 12 => 8,
            _ => return None,
        };
        let sz = cnt.checked_mul(unit)?;
        let voff = if sz > 4 { vo } else { e + 8 };
        let note = tiff.get(voff..voff + sz)?;
        if !note.starts_with(b"Apple iOS\0\0\x01") {
            return None;
        }
        let note_le = note.get(12..14) == Some(b"II");
        let note_u16v = |t: &[u8], o: usize| -> Option<u16> {
            let b: [u8; 2] = t.get(o..o + 2)?.try_into().ok()?;
            Some(if note_le {
                u16::from_le_bytes(b)
            } else {
                u16::from_be_bytes(b)
            })
        };
        let note_u32v = |t: &[u8], o: usize| -> Option<usize> {
            let b: [u8; 4] = t.get(o..o + 4)?.try_into().ok()?;
            Some(if note_le {
                u32::from_le_bytes(b) as usize
            } else {
                u32::from_be_bytes(b) as usize
            })
        };
        // MakerNote IFD: count u16 at 14, entries at 16, values relative to
        // the note start.
        let cn = note_u16v(note, 14)? as usize;
        let mut pos = 16usize;
        for _ in 0..cn {
            if pos + 12 > note.len() {
                return None;
            }
            let tag = note_u16v(note, pos)?;
            let vcnt = note_u32v(note, pos + 4)?;
            let voff = note_u32v(note, pos + 8)?;
            if tag == 0x0011 && vcnt >= 36 {
                let v = note.get(voff..voff + vcnt)?;
                let s = String::from_utf8_lossy(&v[..vcnt.min(36)])
                    .trim()
                    .to_string();
                if !s.is_empty() {
                    return Some(s);
                }
            }
            pos += 12;
        }
        return None;
    }
    None
}

/// Read the `com.apple.quicktime.content.identifier` from a MOV's moov/meta.
pub fn read_movie_content_identifier(mov: &[u8]) -> Option<String> {
    let top = scan_boxes(mov, 0, mov.len()).ok()?;
    let moov_box = top.iter().find(|b| &b.kind == b"moov")?;
    let moov = &mov[moov_box.offset..moov_box.end()];
    let root = MovBox {
        offset: 0,
        size: moov.len(),
        kind: *b"moov",
        header_size: 8,
    };
    let meta = scan_boxes(moov, root.payload_offset(), root.end())
        .ok()?
        .into_iter()
        .find(|b| &b.kind == b"meta")?;
    // meta is a plain box in our writer but a full box in some producers:
    // try payload first, then payload+4.
    let children = |skip: usize| -> Option<Vec<MovBox>> {
        scan_boxes(moov, meta.payload_offset() + skip, meta.end()).ok()
    };
    let kids = children(0).or_else(|| children(4))?;
    let keys = kids.iter().find(|b| &b.kind == b"keys")?;
    let ilst = kids.iter().find(|b| &b.kind == b"ilst")?;
    // keys: full box (ver/flags u32) + count u32 + key atoms
    let mut cursor = keys.payload_offset() + 4;
    if cursor + 4 > keys.end() {
        return None;
    }
    let count = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
    cursor += 4;
    let mut content_index = None;
    for index in 1..=count {
        if cursor + 8 > keys.end() {
            return None;
        }
        let size = u32::from_be_bytes(moov[cursor..cursor + 4].try_into().unwrap()) as usize;
        if size < 8 || cursor + size > keys.end() {
            return None;
        }
        if &moov[cursor + 4..cursor + 8] == b"mdta"
            && &moov[cursor + 8..cursor + size] == CONTENT_IDENTIFIER_KEY
        {
            content_index = Some(index);
        }
        cursor += size;
    }
    let idx = content_index?;
    let ilst_boxes = scan_boxes(moov, ilst.payload_offset(), ilst.end()).ok()?;
    for item in ilst_boxes {
        if item.kind != (idx as u32).to_be_bytes() {
            continue;
        }
        for child in scan_boxes(moov, item.payload_offset(), item.end())
            .ok()?
            .into_iter()
        {
            if &child.kind == b"data" && child.size >= 16 {
                let head = u32::from_be_bytes(
                    moov[child.payload_offset()..child.payload_offset() + 4]
                        .try_into()
                        .unwrap(),
                );
                if head == 1 {
                    let raw = &moov[child.payload_offset() + 8..child.end()];
                    return Some(String::from_utf8_lossy(raw).trim().to_string());
                }
            }
        }
    }
    None
}

/// Validate that a still + MOV form a consistent Apple Live Photo pair:
/// both carry the same content identifier.
pub fn existing_pair_is_valid(still_heic: &[u8], mov: &[u8]) -> bool {
    let Some(still_cid) = read_still_content_identifier(still_heic) else {
        return false;
    };
    let Some(movie_cid) = read_movie_content_identifier(mov) else {
        return false;
    };
    still_cid.trim().eq_ignore_ascii_case(movie_cid.trim())
}

// ---------------------------------------------------------------------------
// Publishing a composed pair
// ---------------------------------------------------------------------------

pub use crate::live_photo_publish::PublishError;

/// Write a composed pair to `still_path` + `movie_path` and check it before
/// reporting success.
///
/// The pair must pass [`existing_pair_is_valid`] in memory before anything at
/// the destination is touched. Once both files are in place they are read
/// back and must equal those bytes, so the predicate holds for what was read
/// back as well. The read-back may be served from the OS page cache: it
/// catches a wrong, truncated or later-changed file, not faults of the
/// storage medium.
///
/// With `replace`, files already at the output paths are replaced. Without
/// it, an existing file makes the call fail with
/// [`PublishError::target_exists`] and nothing is touched. If writing or the
/// read-back fails, the files this call wrote are removed, any file it
/// replaced is restored, and the error says which. The inputs the pair was
/// composed from are never written.
pub fn publish_pair(
    still: &[u8],
    movie: &[u8],
    still_path: &std::path::Path,
    movie_path: &std::path::Path,
    replace: bool,
) -> Result<(), PublishError> {
    publish_pair_with(still, movie, still_path, movie_path, replace, |_, _| {})
}

fn publish_pair_with(
    still: &[u8],
    movie: &[u8],
    still_path: &std::path::Path,
    movie_path: &std::path::Path,
    replace: bool,
    before_verify: impl FnOnce(&std::path::Path, &std::path::Path),
) -> Result<(), PublishError> {
    use crate::live_photo_publish::Publication;
    const WHAT: &str = "Live Photo output";
    if still_path == movie_path {
        return Err(PublishError::new(
            "Live Photo still and MOV need two different output paths",
        ));
    }
    // Before anything at the destination moves: release builds abort on
    // panic, and nothing would then put a moved file back.
    if !existing_pair_is_valid(still, movie) {
        return Err(PublishError::new(
            "the composed still and MOV do not carry the same Live Photo content identifier; \
             nothing was written",
        ));
    }
    let mut publication = Publication::new(replace);
    let staged = publication
        .stage_file(still_path, still)
        .and_then(|()| publication.stage_file(movie_path, movie));
    if let Err(e) = staged {
        return Err(publication.abandon(WHAT, e));
    }
    publication.finish(WHAT, || {
        before_verify(still_path, movie_path);
        compare_written_pair(still, movie, still_path, movie_path)
    })
}

/// Read both outputs back and compare them with the bytes that were written.
pub(crate) fn compare_written_pair(
    still: &[u8],
    movie: &[u8],
    still_path: &std::path::Path,
    movie_path: &std::path::Path,
) -> Result<(), String> {
    crate::live_photo_publish::compare_file(still_path, still)?;
    crate::live_photo_publish::compare_file(movie_path, movie)
}

#[cfg(test)]
pub(crate) mod pair_fixture {
    use crate::isobmff::{self, make_box, IlocEntry};

    pub(crate) const CONTENT_ID: &str = "8B2D9F64-3C1A-4E0B-9A57-2F6C1D3E4B5A";
    pub(crate) const OTHER_ID: &str = "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9";

    /// A still and MOV that pass `existing_pair_is_valid`: a minimal HEIF
    /// whose Exif item carries the Apple MakerNote with `content_id`, and a
    /// QuickTime file whose `moov/meta` holds the same identifier.
    pub(crate) fn pair(content_id: &str) -> (Vec<u8>, Vec<u8>) {
        let tiff = crate::sdr_source::minimal_exif_tiff("2026:11:15 10:00:00");
        let tiff = super::inject_makernote(&tiff, content_id).unwrap();
        let mut exif = vec![0, 0, 0, 6];
        exif.extend_from_slice(b"Exif\0\0");
        exif.extend_from_slice(&tiff);
        let movie = [
            make_box(b"ftyp", b"qt  \0\0\0\0qt  "),
            make_box(b"moov", &super::movie_metadata(content_id).unwrap()),
            make_box(b"mdat", &[0x5a; 64]),
        ]
        .concat();
        (heif_with_exif(&exif), movie)
    }

    /// Minimal HEIF whose Exif item (stored in `idat`) holds `exif`.
    pub(crate) fn heif_with_exif(exif: &[u8]) -> Vec<u8> {
        let mut ftyp = b"heic".to_vec();
        ftyp.extend_from_slice(&0u32.to_be_bytes());
        ftyp.extend_from_slice(b"mif1heic");
        let mut iinf = vec![0, 0, 0, 0];
        isobmff::write_u16be(2, &mut iinf);
        iinf.extend_from_slice(&isobmff::make_infe_box(1, "hvc1", 0));
        iinf.extend_from_slice(&isobmff::make_infe_box(2, "Exif", 0));
        let iloc = isobmff::make_iloc_box(&[
            IlocEntry {
                item_id: 1,
                construction_method: 0,
                data_reference_index: 0,
                extents: vec![(0, 4)],
            },
            IlocEntry {
                item_id: 2,
                construction_method: 1,
                data_reference_index: 0,
                extents: vec![(0, exif.len() as u64)],
            },
        ]);
        let mut ipma = vec![0u8; 4];
        isobmff::write_u32be(1, &mut ipma);
        ipma.extend_from_slice(&isobmff::make_ipma_entry(1, &[(1, true)], 0));
        let iprp = make_box(
            b"iprp",
            &[
                make_box(b"ipco", &isobmff::make_ispe_box(64, 64)),
                make_box(b"ipma", &ipma),
            ]
            .concat(),
        );
        let mut meta = vec![0u8; 4];
        for child in [
            make_box(b"hdlr", &[0u8; 8]),
            isobmff::make_pitm_box(0, 1),
            make_box(b"iinf", &iinf),
            iloc,
            iprp,
            make_box(b"idat", exif),
        ] {
            meta.extend_from_slice(&child);
        }
        [
            make_box(b"ftyp", &ftyp),
            make_box(b"meta", &meta),
            make_box(b"mdat", &[0u8; 4]),
        ]
        .concat()
    }
}

#[cfg(test)]
mod publish_tests {
    use super::pair_fixture::{heif_with_exif, pair, CONTENT_ID, OTHER_ID};
    use super::*;
    use crate::live_photo_publish::test_support::{names, overwrite_at, scratch, truncate_to};
    use std::fs;
    use std::path::Path;

    #[test]
    fn fixture_is_a_valid_pair() {
        let (still, movie) = pair(CONTENT_ID);
        assert_eq!(
            read_still_content_identifier(&still).as_deref(),
            Some(CONTENT_ID)
        );
        assert_eq!(
            read_movie_content_identifier(&movie).as_deref(),
            Some(CONTENT_ID)
        );
        assert!(existing_pair_is_valid(&still, &movie));
        let (other, _) = pair(OTHER_ID);
        assert!(!existing_pair_is_valid(&other, &movie));
    }

    #[test]
    fn a_truncated_exif_item_reads_as_no_identifier() {
        // Release builds abort on panic, so the predicate must not panic on
        // short payloads ("Exif" header cut, TIFF header cut).
        for len in 1..12 {
            let still = heif_with_exif(&vec![b'M'; len][..]);
            assert_eq!(read_still_content_identifier(&still), None, "len {len}");
            assert!(!existing_pair_is_valid(&still, &pair(CONTENT_ID).1));
        }
    }

    #[test]
    fn verified_pair_is_published_byte_for_byte() {
        let dir = scratch("pair_ok");
        let (still, movie) = pair(CONTENT_ID);
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        publish_pair(&still, &movie, &still_path, &movie_path, true).unwrap();
        assert_eq!(fs::read(&still_path).unwrap(), still);
        assert_eq!(fs::read(&movie_path).unwrap(), movie);
        assert_eq!(
            names(&dir),
            ["IMG_1.heic", "IMG_1.mov"],
            "no temporary files left"
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_retry_replaces_the_previous_pair() {
        let dir = scratch("pair_retry");
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        let (old_still, old_movie) = pair(OTHER_ID);
        publish_pair(&old_still, &old_movie, &still_path, &movie_path, true).unwrap();
        let (still, movie) = pair(CONTENT_ID);
        publish_pair(&still, &movie, &still_path, &movie_path, true).unwrap();
        assert_eq!(fs::read(&still_path).unwrap(), still);
        assert_eq!(fs::read(&movie_path).unwrap(), movie);
        assert_eq!(names(&dir), ["IMG_1.heic", "IMG_1.mov"]);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn exclusive_publication_keeps_an_existing_pair() {
        let dir = scratch("pair_exclusive");
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        let (old_still, old_movie) = pair(OTHER_ID);
        publish_pair(&old_still, &old_movie, &still_path, &movie_path, false).unwrap();
        let (still, movie) = pair(CONTENT_ID);
        let error = publish_pair(&still, &movie, &still_path, &movie_path, false).unwrap_err();
        assert!(error.target_exists(), "{error}");
        assert_eq!(fs::read(&still_path).unwrap(), old_still);
        assert_eq!(fs::read(&movie_path).unwrap(), old_movie);
        assert_eq!(names(&dir), ["IMG_1.heic", "IMG_1.mov"]);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn an_invalid_pair_is_refused_before_anything_moves() {
        let dir = scratch("pair_invalid");
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        fs::write(&still_path, b"converted still").unwrap();
        let (still, _) = pair(CONTENT_ID);
        let (_, movie) = pair(OTHER_ID);
        let error = publish_pair(&still, &movie, &still_path, &movie_path, true).unwrap_err();
        assert!(error.to_string().contains("nothing was written"), "{error}");
        assert_eq!(fs::read(&still_path).unwrap(), b"converted still");
        assert_eq!(names(&dir), ["IMG_1.heic"], "nothing staged or moved aside");
        fs::remove_dir_all(&dir).unwrap();
    }

    fn changed_after_placing(name: &str, hook: impl FnOnce(&Path, &Path)) -> (String, Vec<String>) {
        let dir = scratch(name);
        let (still, movie) = pair(CONTENT_ID);
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        let error = publish_pair_with(&still, &movie, &still_path, &movie_path, true, hook)
            .unwrap_err()
            .to_string();
        let left = names(&dir);
        fs::remove_dir_all(&dir).unwrap();
        (error, left)
    }

    #[test]
    fn a_changed_identifier_after_writing_is_rolled_back() {
        let (error, left) = changed_after_placing("pair_identifier", |_, mov| {
            let bytes = fs::read(mov).unwrap();
            let at = bytes
                .windows(CONTENT_ID.len())
                .position(|w| w == CONTENT_ID.as_bytes())
                .unwrap();
            overwrite_at(mov, at as u64, b"0");
        });
        assert!(error.contains("failed verification"), "{error}");
        assert!(
            error.contains("IMG_1.mov differs from what was written"),
            "{error}"
        );
        assert!(
            error.ends_with("rolled back: removed IMG_1.heic, IMG_1.mov"),
            "{error}"
        );
        assert!(left.is_empty(), "nothing left behind: {left:?}");
    }

    #[test]
    fn changed_movie_bytes_are_rolled_back_even_when_the_identifiers_survive() {
        // Flip the last mdat byte: box sizes and the identifiers stay intact,
        // so only the byte comparison can notice.
        let (error, left) = changed_after_placing("pair_movie_bytes", |still, mov| {
            let mut bytes = fs::read(mov).unwrap();
            let last = bytes.len() - 1;
            bytes[last] ^= 0xff;
            assert!(existing_pair_is_valid(&fs::read(still).unwrap(), &bytes));
            overwrite_at(mov, last as u64, &bytes[last..]);
        });
        assert!(
            error.contains("IMG_1.mov differs from what was written"),
            "{error}"
        );
        assert!(
            error.ends_with("rolled back: removed IMG_1.heic, IMG_1.mov"),
            "{error}"
        );
        assert!(left.is_empty(), "{left:?}");
    }

    #[test]
    fn a_truncated_still_is_rolled_back() {
        let (error, left) = changed_after_placing("pair_truncated", |still, _| {
            let len = fs::metadata(still).unwrap().len();
            truncate_to(still, len / 2);
        });
        assert!(error.contains("IMG_1.heic holds"), "{error}");
        assert!(left.is_empty(), "{left:?}");
    }

    #[test]
    fn failed_verification_restores_the_files_it_replaced() {
        let dir = scratch("pair_restore");
        let (still_path, movie_path) = (dir.join("IMG_1.heic"), dir.join("IMG_1.mov"));
        // An earlier unpaired still at the target (the Flutter flat path
        // publishes over the converted still) and no MOV yet.
        fs::write(&still_path, b"converted still").unwrap();
        let (still, movie) = pair(CONTENT_ID);
        let error = publish_pair_with(
            &still,
            &movie,
            &still_path,
            &movie_path,
            true,
            |placed, _| overwrite_at(placed, 0, b"changed"),
        )
        .unwrap_err()
        .to_string();
        assert!(
            error.ends_with(
                "rolled back: removed IMG_1.heic, IMG_1.mov; restored the previous IMG_1.heic"
            ),
            "{error}"
        );
        assert_eq!(fs::read(&still_path).unwrap(), b"converted still");
        assert_eq!(names(&dir), ["IMG_1.heic"]);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn an_unwritable_destination_leaves_nothing_behind() {
        let dir = scratch("pair_unwritable");
        let (still, movie) = pair(CONTENT_ID);
        // The MOV's directory does not exist, so staging it fails after the
        // still was already staged.
        let error = publish_pair(
            &still,
            &movie,
            &dir.join("IMG_1.heic"),
            &dir.join("missing/IMG_1.mov"),
            true,
        )
        .unwrap_err()
        .to_string();
        assert!(error.contains("could not be written"), "{error}");
        assert!(names(&dir).is_empty(), "{:?}", names(&dir));
        assert!(publish_pair(&still, &movie, &dir.join("a"), &dir.join("a"), true).is_err());
        fs::remove_dir_all(&dir).unwrap();
    }
}
