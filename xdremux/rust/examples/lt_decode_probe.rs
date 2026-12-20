// Decode the stored linear-thumbnail item of a styled HEIC and report
// Apple-Log-decoded luma statistics per quadrant (plan 0.5.0-C evidence).
//
//   lt_decode_probe <styled.heic> [more.heic ...]
//
// The linear thumbnail is located by its auxC URN, decoded with rust_h265,
// and its Y plane is inverted through Apple Log (`apple_log::decode`,
// code/255 for 8-bit streams) and scaled by the Styles baseline exposure
// (key 4 = 4.0). Comparing a gain-applied thumbnail against an SDR-only
// one shows the HDR headroom in the bright quadrant.
use xdremux_core::isobmff;

fn hvcc_payload(raw: &[u8]) -> Option<&[u8]> {
    if raw.len() > 8 && &raw[4..8] == b"hvcC" {
        Some(&raw[8..])
    } else {
        None
    }
}

fn item_payload(data: &[u8], meta: &isobmff::ParsedMeta, item_id: u32) -> Vec<u8> {
    let entry = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == item_id)
        .expect("iloc entry");
    let idat_start = isobmff::find_idat_box(data)
        .map(|b| b.data_start as u64)
        .unwrap_or(0);
    let base = if entry.construction_method == 1 {
        idat_start
    } else {
        0
    };
    let mut out = Vec::new();
    for &(off, len) in &entry.extents {
        let start = (base + off) as usize;
        out.extend_from_slice(&data[start..start + len as usize]);
    }
    out
}

fn prop_raw<'a>(meta: &'a isobmff::ParsedMeta, item_id: u32, ptype: &str) -> Option<&'a [u8]> {
    let entry = meta.ipma_entries.iter().find(|e| e.item_id == item_id)?;
    entry.associations.iter().find_map(|(index, _)| {
        meta.props
            .iter()
            .find(|p| p.index == *index && p.ptype == ptype)
            .map(|p| p.raw.as_slice())
    })
}

fn main() {
    for path in std::env::args().skip(1) {
        let data = std::fs::read(&path).expect("read input");
        let meta = isobmff::parse_source_meta(&data).expect("parse meta");
        let urn = b"tag:apple.com,2023:photo:aux:linearthumbnail";
        let lt_id = meta
            .items
            .iter()
            .find(|item| {
                meta.ipma_entries
                    .iter()
                    .filter(|e| e.item_id == item.item_id)
                    .flat_map(|e| e.associations.iter())
                    .filter_map(|(index, _)| meta.props.iter().find(|p| p.index == *index))
                    .any(|p| p.ptype == "auxC" && p.raw.windows(urn.len()).any(|w| w == urn))
            })
            .map(|item| item.item_id)
            .expect("linear thumbnail item");
        let hvcc = hvcc_payload(prop_raw(&meta, lt_id, "hvcC").expect("thumbnail hvcC"))
            .expect("hvcC payload")
            .to_vec();
        let payload = item_payload(&data, &meta, lt_id);
        let length_size = (hvcc[21] & 0x03) as usize + 1;
        let mut annex_b = Vec::new();
        {
            let array_count = hvcc[22] as usize;
            let mut position = 23usize;
            for _ in 0..array_count {
                position += 1;
                let count = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
                position += 2;
                for _ in 0..count {
                    let length = u16::from_be_bytes([hvcc[position], hvcc[position + 1]]) as usize;
                    position += 2;
                    annex_b.extend_from_slice(&[0, 0, 0, 1]);
                    annex_b.extend_from_slice(&hvcc[position..position + length]);
                    position += length;
                }
            }
        }
        let mut position = 0usize;
        while position + length_size <= payload.len() {
            let mut nal_length = 0usize;
            for b in &payload[position..position + length_size] {
                nal_length = (nal_length << 8) | *b as usize;
            }
            position += length_size;
            if position + nal_length > payload.len() {
                break;
            }
            annex_b.extend_from_slice(&[0, 0, 0, 1]);
            annex_b.extend_from_slice(&payload[position..position + nal_length]);
            position += nal_length;
        }
        let mut decoder = rust_h265::Decoder::new();
        let mut frame = None;
        for nal in rust_h265::parse_annex_b(&annex_b) {
            if let Ok(Some(f)) = decoder.decode_nal(&nal) {
                frame = Some(f);
                break;
            }
        }
        let frame = frame.or_else(|| decoder.flush()).expect("decode thumbnail");
        let raw_max = match &frame.y {
            rust_h265::PixelData::U8(v) => v.iter().copied().max().unwrap_or(0) as u32,
            rust_h265::PixelData::U16(v) => v.iter().copied().max().unwrap_or(0) as u32,
        };
        let code_max = ((1u32 << frame.bit_depth) - 1) as f64;
        let linear: Vec<f64> = match &frame.y {
            rust_h265::PixelData::U8(v) => v
                .iter()
                .map(|&code| xdremux_core::apple_log::decode(f64::from(code) / code_max) * 4.0)
                .collect(),
            rust_h265::PixelData::U16(v) => v
                .iter()
                .map(|&code| xdremux_core::apple_log::decode(f64::from(code) / code_max) * 4.0)
                .collect(),
        };
        eprintln!(
            " raw code max={raw_max} (max_code={code_max:.0}) samples={}",
            linear.len()
        );
        let (w, h) = (frame.width as usize, frame.height as usize);
        let quadrant = |x_range: std::ops::Range<usize>, y_range: std::ops::Range<usize>| -> f64 {
            let mut sum = 0.0;
            let mut n = 0usize;
            for y in y_range {
                for x in x_range.clone() {
                    sum += linear[y * w + x];
                    n += 1;
                }
            }
            sum / n.max(1) as f64
        };
        let max = linear.iter().copied().fold(f64::MIN, f64::max);
        println!(
            "{path}: thumb {}x{} bit_depth={} linY max={max:.3} TL={:.3} TR={:.3} BL={:.3} BR={:.3} C={:.3}",
            frame.width,
            frame.height,
            frame.bit_depth,
            quadrant(0..w / 4, 0..h / 4),
            quadrant(w * 3 / 4..w, 0..h / 4),
            quadrant(0..w / 4, h * 3 / 4..h),
            quadrant(w * 3 / 4..w, h * 3 / 4..h),
            quadrant(w / 4..w * 3 / 4, h / 4..h * 3 / 4),
        );
    }
}
