//! HEIF decoder selection is scoped to one synchronous conversion.
use std::cell::Cell;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decoder {
    Rust,
    #[cfg(feature = "libheif-decoder")]
    Libheif,
}

impl Default for Decoder {
    fn default() -> Self {
        #[cfg(feature = "libheif-decoder")]
        if crate::codec_capabilities::native_decoder_name().is_some() {
            return Self::Libheif;
        }
        Self::Rust
    }
}

// Preview and legacy APIs without a conversion request keep their existing path.
thread_local! {
    static CURRENT: Cell<Decoder> = const { Cell::new(Decoder::Rust) };
}

impl Decoder {
    pub fn parse(name: &str) -> Result<Self, String> {
        match name {
            "rust" => Ok(Self::Rust),
            #[cfg(feature = "libheif-decoder")]
            "libheif" => Ok(Self::Libheif),
            _ => Err(format!("HEIF decoder unavailable in this build: {name}")),
        }
    }

    pub fn scoped<T>(self, work: impl FnOnce() -> T) -> T {
        struct Restore(Decoder);
        impl Drop for Restore {
            fn drop(&mut self) {
                CURRENT.set(self.0);
            }
        }
        let _restore = Restore(CURRENT.replace(self));
        work()
    }
}

pub(crate) fn native() -> bool {
    CURRENT.get() != Decoder::Rust
}

#[cfg(any(feature = "libheif-decoder", test))]
use heif_oxide::HeifError;

#[cfg(any(feature = "libheif-decoder", test))]
pub(crate) fn is_chroma_gap(error: &HeifError) -> bool {
    matches!(error, HeifError::Codec(message) if message == "unsupported: 4:2:2 chroma format")
}

#[cfg(feature = "libheif-decoder")]
fn decode(data: &[u8], item_id: u32, channels: u8) -> Result<(Vec<u8>, u32, u32, u8), String> {
    use std::ffi::{c_char, CStr};
    extern "C" {
        fn xdremux_heif_decode(
            input: *const u8,
            input_len: usize,
            item_id: u32,
            channels: u8,
            bit_depth: *mut u8,
            output: *mut *mut u8,
            output_len: *mut usize,
            width: *mut u32,
            height: *mut u32,
            error: *mut c_char,
            error_len: usize,
        ) -> i32;
        fn xdremux_heif_free_rgb(pixels: *mut u8);
    }
    struct Buffer(*mut u8);
    impl Drop for Buffer {
        fn drop(&mut self) {
            unsafe {
                xdremux_heif_free_rgb(self.0);
            }
        }
    }
    let mut depth = 0;
    let mut raw = std::ptr::null_mut();
    let (mut len, mut w, mut h) = (0usize, 0u32, 0u32);
    let mut error = [0 as c_char; 512];
    // SAFETY: input lives through the synchronous decode, output pointers are
    // initialized by the helper; Buffer always frees using the same allocator.
    let ok = unsafe {
        xdremux_heif_decode(
            data.as_ptr(),
            data.len(),
            item_id,
            channels,
            &mut depth,
            &mut raw,
            &mut len,
            &mut w,
            &mut h,
            error.as_mut_ptr(),
            error.len(),
        )
    };
    let buffer = Buffer(raw);
    if ok != 1 {
        return Err(unsafe { CStr::from_ptr(error.as_ptr()) }
            .to_string_lossy()
            .into_owned());
    }
    let expected = (w as usize)
        .checked_mul(h as usize)
        .and_then(|n| {
            n.checked_mul(match channels {
                0 => 3,
                3 if depth == 8 => 3,
                1 if depth <= 8 => 1,
                1 => 2,
                _ => 6,
            })
        })
        .ok_or("native HEIF output size overflow")?;
    if raw.is_null()
        || w == 0
        || h == 0
        || u64::from(w) * u64::from(h) > 64 * 1024 * 1024
        || len != expected
    {
        return Err("invalid native HEIF output buffer".into());
    }
    let mut pixels = Vec::new();
    pixels
        .try_reserve_exact(len)
        .map_err(|_| "cannot allocate Rust HEIF pixels")?;
    // SAFETY: success returns an allocated, initialized buffer of exactly len.
    pixels.extend_from_slice(unsafe { std::slice::from_raw_parts(buffer.0, len) });
    drop(buffer);
    Ok((pixels, w, h, depth))
}

#[cfg(feature = "libheif-decoder")]
pub(crate) fn native_item(
    data: &[u8],
    id: u32,
    channels: u8,
) -> Result<(Vec<u16>, u32, u32, u8), String> {
    let (bytes, w, h, depth) = decode(data, id, channels)?;
    let codes = if depth == 8 {
        bytes.into_iter().map(u16::from).collect()
    } else {
        bytes
            .chunks_exact(2)
            .map(|b| u16::from_le_bytes([b[0], b[1]]))
            .collect()
    };
    Ok((codes, w, h, depth))
}

#[cfg(feature = "libheif-decoder")]
pub(crate) fn native_display(data: &[u8]) -> Result<(Vec<u8>, u32, u32), String> {
    let (pixels, w, h, _) = decode(data, 0, 0)?;
    Ok((pixels, w, h))
}

#[cfg(feature = "libheif-decoder")]
pub(crate) fn native_rgb(data: &[u8]) -> Result<(Vec<u8>, u32, u32), String> {
    let (pixels, w, h) = native_display(data)?;
    // libheif applies HEIF irot/imir/clap. EXIF is only a fallback when the
    // container declares no rotation/mirror; never rotate twice.
    let parsed = crate::isobmff::parse_source_meta(data)?;
    let transformed = parsed
        .ipma_entries
        .iter()
        .filter(|e| e.item_id == parsed.primary_id)
        .flat_map(|e| &e.associations)
        .any(|(index, _)| {
            parsed
                .props
                .iter()
                .any(|p| p.index == *index && (p.ptype == "irot" || p.ptype == "imir"))
        });
    if transformed {
        return Ok((pixels, w, h));
    }
    let top = crate::isobmff::parse_boxes(data, 0, data.len());
    let meta = top
        .iter()
        .find(|b| &b.btype == b"meta")
        .ok_or("missing HEIF meta")?;
    let children = crate::isobmff::parse_boxes(data, meta.data_start + 4, meta.data_end);
    let idat = children.iter().find(|b| &b.btype == b"idat");
    let orientation =
        crate::exif::read_heif_exif_orientation(data, &parsed.items, &parsed.iloc_entries, idat)?;
    if orientation == crate::exif::ExifOrientation::Normal {
        return Ok((pixels, w, h));
    }
    crate::isobmff_write::orient_gainmap_pixels(&pixels, w, h, 3, w as usize * 3, orientation)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_the_chroma_gap_can_trigger_native_retry() {
        use crate::isobmff_write::graph_fixture::{image, make_graph_heic_with_properties};
        use crate::{hevc, isobmff};
        let stream = include_bytes!("../vendor/rust_h265/testdata/unsupported_422_x265_64x64.h265");
        let hvcc = hevc::extract_hvcc_config_with_chroma(stream, 2).unwrap();
        let mut primary = image("hvc1", 0, false, vec![]);
        primary.payload =
            hevc::hevc_byte_stream_to_length_prefixed(&hevc::drop_parameter_nals(stream));
        primary.assocs = vec![(4, true), (5, true)];
        let props = [
            isobmff::make_ispe_box(64, 64),
            isobmff::make_box(b"hvcC", &hvcc),
        ]
        .concat();
        let data = make_graph_heic_with_properties(&[primary], &props);
        let error = heif_oxide::decode_bytes(&data).err().expect("4:2:2");
        assert!(is_chroma_gap(&error), "{error:?}");
        assert!(!is_chroma_gap(&HeifError::Codec(
            "invalid HEVC bitstream".into()
        )));
        assert!(!is_chroma_gap(&HeifError::Invalid(
            "container error".into()
        )));
        assert!(!is_chroma_gap(&HeifError::Unsupported(
            "external references".into()
        )));
    }
    #[cfg(feature = "libheif-decoder")]
    #[test]
    fn native_decoder_rejects_invalid_input() {
        assert!(native_rgb(b"not HEIF").is_err());
        assert!(native_rgb(&[]).is_err());
    }
}
