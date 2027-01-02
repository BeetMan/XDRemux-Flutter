// Decode the ISO 21496-1 gain map of a HEIC (plan 0.5.0-C1 probe).
//
//   gain_probe <file.heic> [rust|libheif] [raw.u16le]
//
// Prints the located tmap metadata, the decoded plane geometry/bit depth,
// code statistics, and the reconstructed scene value of a mid-tone base
// sample at the four corners — enough to see the plane decoded at native
// depth and the highlight side carrying gain.
fn main() {
    let path = std::env::args()
        .nth(1)
        .expect("usage: gain_probe <file.heic> [rust|libheif] [raw.u16le]");
    let data = std::fs::read(&path).expect("read input");
    let meta = xdremux_core::isobmff::parse_source_meta(&data).expect("parse meta");
    let backend = std::env::args().nth(2).unwrap_or_else(|| "rust".into());
    let decoder = xdremux_core::heif_decode::Decoder::parse(&backend).unwrap();
    let start = std::time::Instant::now();
    let plane = decoder
        .scoped(|| xdremux_core::linear_thumbnail::decode_iso_gain_map(&data, &meta))
        .expect("decode_iso_gain_map");
    println!("{backend} decode: {:?}", start.elapsed());
    if let Some(path) = std::env::args().nth(3) {
        let bytes: Vec<_> = plane.samples.iter().flat_map(|v| v.to_le_bytes()).collect();
        std::fs::write(path, bytes).unwrap();
    }
    println!(
        "gain plane: {}x{} channels={} bit_depth={} base_is_hdr={}",
        plane.width, plane.height, plane.channels, plane.bit_depth, plane.base_rendition_is_hdr
    );
    for (c, p) in plane.params.iter().enumerate() {
        println!(
            " channel {c}: min_log2={} max_log2={} gamma={} offset_sdr={} offset_hdr={}",
            p.min_log2, p.max_log2, p.gamma, p.offset_sdr, p.offset_hdr
        );
    }
    let min = plane.samples.iter().min().copied().unwrap_or(0);
    let max = plane.samples.iter().max().copied().unwrap_or(0);
    let mean: f64 = plane.samples.iter().map(|&v| f64::from(v)).sum::<f64>()
        / plane.samples.len().max(1) as f64;
    println!(
        "codes: min={min} mean={mean:.1} max={max} (max_code={})",
        plane.plane().max_code()
    );
    let (w, h) = (plane.width, plane.height);
    for (label, x, y) in [
        ("top-left", 0, 0),
        ("top-right", w - 1, 0),
        ("bottom-left", 0, h - 1),
        ("bottom-right", w - 1, h - 1),
        ("center", w / 2, h / 2),
    ] {
        let scene = plane.plane().scene_sample(0.25, x, y, w, h, 0);
        println!(" {label}: scene(0.25)={scene:.4}");
    }
}
