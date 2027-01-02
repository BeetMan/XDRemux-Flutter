use xdremux_core::isobmff;

fn main() {
    let path = std::env::args().nth(1).unwrap();
    let data = std::fs::read(path).unwrap();
    let meta = isobmff::parse_source_meta(&data).unwrap();
    for item_id in [10000u32] {
        let entry = meta
            .ipma_entries
            .iter()
            .find(|e| e.item_id == item_id)
            .unwrap();
        for &(index, _) in &entry.associations {
            let prop = meta.props.iter().find(|p| p.index == index).unwrap();
            if prop.ptype != "hvcC" {
                continue;
            }
            let rec = &prop.raw[8..];
            let mut pos = 23usize;
            for _ in 0..rec[22] {
                let nal_type = rec[pos] & 0x3f;
                pos += 1;
                let count = u16::from_be_bytes([rec[pos], rec[pos + 1]]) as usize;
                pos += 2;
                for _ in 0..count {
                    let len = u16::from_be_bytes([rec[pos], rec[pos + 1]]) as usize;
                    pos += 2;
                    let nal = &rec[pos..pos + len];
                    pos += len;
                    if nal_type == 33 {
                        // parse_sps expects RBSP without the two-byte NAL header; remove EPB roughly via rust parser helper not public.
                        let mut rbsp = Vec::new();
                        let mut zeros = 0;
                        for &b in &nal[2..] {
                            if zeros == 2 && b == 3 {
                                zeros = 0;
                                continue;
                            }
                            rbsp.push(b);
                            zeros = if b == 0 { zeros + 1 } else { 0 };
                        }
                        match rust_h265::parse_sps(&rbsp) {
                            Ok(sps) => println!("sps chroma={} bitdepth={}/{} color={:?} fullrange={:?} chromaloc={:?}",sps.chroma_format_idc,sps.bit_depth_luma,sps.bit_depth_chroma,sps.vui.colour_description,sps.vui.video_full_range_flag,sps.vui.chroma_sample_loc_type),
                            Err(e) => println!("sps err {e:?}"),
                        }
                    }
                }
            }
        }
    }
}
