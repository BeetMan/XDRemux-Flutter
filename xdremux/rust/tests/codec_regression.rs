//! Compare two HDR Lab runs created with the U7b sample matrix.
//! See docs/validation/v1.5.0-u7b-decode.md for the manifest and command.
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;
use xdremux_core::iso21496::{build_iso_metadata_from_uhdr, IsoMeta};
use xdremux_core::isobmff::{find_idat_box, parse_source_meta};
use xdremux_core::jpeg_decode::decode_jpeg_to_rgb;
use xdremux_core::jpeg_export::{index_dual_layer_jpeg, ISO_GAIN_MAP_APP2_IDENTIFIER};
use xdremux_core::motion_photo::parse_motion_photo;
use xdremux_core::uhdr_jpeg;

#[path = "common/hdr_reconstruction.rs"]
mod hdr_reconstruction;
use hdr_reconstruction::{gain_log2, scene, to_linear, weight};

struct Layers {
    base: (Vec<u8>, u32, u32),
    gain: (Vec<u8>, u32, u32),
    gain_channels: u8,
    iso_parameters: Vec<u8>,
    meta: IsoMeta,
    icc: Option<Vec<u8>>,
}

fn decode(data: &[u8]) -> Layers {
    let index = index_dual_layer_jpeg(data).unwrap();
    assert!(index.base_has_iso_declaration);
    // UHDR expands shared parameters to RGB and converts rationals to floats.
    // Compare the original APP2 parameters as well as the reconstructed image.
    let iso_parameters = index
        .gain_map
        .segments
        .iter()
        .filter(|s| s.marker == 0xe2)
        .find_map(|s| data[s.payload.clone()].strip_prefix(ISO_GAIN_MAP_APP2_IDENTIFIER))
        .expect("missing gain-map ISO parameters")
        .to_vec();
    let jpeg = uhdr_jpeg::parse(data).unwrap().unwrap();
    let mut meta = build_iso_metadata_from_uhdr(&jpeg.meta_floats).unwrap();
    meta.use_base_color_space = jpeg.use_base_color_space;
    Layers {
        icc: index.base.icc_profile(data).unwrap(),
        base: decode_jpeg_to_rgb(&data[index.base.range]).unwrap(),
        gain: decode_jpeg_to_rgb(&jpeg.gainmap_jpeg).unwrap(),
        gain_channels: index.gain_map.frame.component_count(),
        iso_parameters,
        meta,
    }
}

#[derive(Default)]
struct Metrics {
    old_y: f64,
    new_y: f64,
    y_error: f64,
    rgb_error: f64,
}

// All samples in the JPEG matrix use Display P3. Evaluate at full headroom,
// sampling the gain plane at each primary pixel's centre.
fn compare(old: &Layers, new: &Layers) -> Metrics {
    assert!(old.icc == new.icc, "primary ICC changed");
    assert_eq!(
        old.gain_channels, new.gain_channels,
        "gain JPEG channels changed"
    );
    assert_eq!(
        old.iso_parameters, new.iso_parameters,
        "ISO gain parameters changed"
    );
    assert_eq!(old.meta, new.meta);
    let (_, w, h) = old.base;
    let (_, gw, gh) = old.gain;
    assert_eq!(
        (w, h, gw, gh),
        (new.base.1, new.base.2, new.gain.1, new.gain.2)
    );
    let meta = &old.meta;
    let weight = weight(meta.hdr_capacity_max.exp2(), meta);
    // 256 base codes × 256 gain codes per channel.
    let lut: Vec<_> = (0..3)
        .map(|channel| {
            (0..65536)
                .map(|i| {
                    let b = to_linear((i >> 8) as f32 / 255.0);
                    let g = gain_log2((i & 255) as f32 / 255.0, channel, meta);
                    f64::from(scene(b, g, weight, channel, meta))
                })
                .collect::<Vec<_>>()
        })
        .collect();

    let mut m = Metrics::default();
    for y in 0..h {
        let gy = (2 * y + 1) * gh / (2 * h);
        for x in 0..w {
            let gx = (2 * x + 1) * gw / (2 * w);
            let i = ((y * w + x) * 3) as usize;
            let j = ((gy * gw + gx) * 3) as usize;
            let mut a = 0.;
            let mut b = 0.;
            for (c, coeff) in [0.22897456, 0.69173852, 0.07928692].into_iter().enumerate() {
                let sample =
                    |s: &Layers| lut[c][s.base.0[i + c] as usize * 256 + s.gain.0[j + c] as usize];
                let (u, v) = (sample(old), sample(new));
                a += u * coeff;
                b += v * coeff;
                m.rgb_error += (u - v).abs();
            }
            m.old_y += a;
            m.new_y += b;
            m.y_error += (a - b).abs();
        }
    }
    let pixels = f64::from(w) * f64::from(h);
    m.old_y /= pixels;
    m.new_y /= pixels;
    m.y_error /= pixels;
    m.rgb_error /= pixels * 3.;
    m
}

#[test]
fn jpeg_metrics_detect_changes_to_either_layer() {
    use xdremux_core::iso21496::build_iso_metadata;
    use xdremux_core::jpeg_export::{assemble_hdr_jpeg, encode_jpeg};
    let image = |red, gain| {
        let b = encode_jpeg(16, 16, 3, &[red, 80, 110].repeat(256)).unwrap();
        let g = encode_jpeg(8, 8, 1, &[gain; 64]).unwrap();
        let jpeg = assemble_hdr_jpeg(&b, &g, &build_iso_metadata(2.0), Default::default()).unwrap();
        decode(&jpeg.bytes)
    };
    let original = image(100, 32);
    let same = compare(&original, &image(100, 32));
    assert_eq!((same.y_error, same.rgb_error), (0., 0.));
    for changed in [image(200, 32), image(100, 192)] {
        let m = compare(&original, &changed);
        assert!(m.new_y > m.old_y && m.rgb_error > 0. && m.y_error > 0.);
    }
}

#[test]
#[should_panic(expected = "ISO gain parameters changed")]
fn jpeg_detects_expansion_of_shared_rgb_parameters() {
    use xdremux_core::iso21496::build_iso_metadata;
    use xdremux_core::jpeg_export::{assemble_hdr_jpeg, encode_jpeg};
    let base = encode_jpeg(16, 16, 3, &[110; 16 * 16 * 3]).unwrap();
    let gain = encode_jpeg(8, 8, 3, &[192, 80, 32].repeat(64)).unwrap();
    let image = |meta: &IsoMeta| {
        let jpeg = assemble_hdr_jpeg(&base, &gain, meta, Default::default()).unwrap();
        decode(&jpeg.bytes)
    };
    let shared = image(&build_iso_metadata(2.0));
    let expanded = image(&shared.meta);
    assert_eq!(shared.meta, expanded.meta);
    compare(&shared, &expanded);
}

fn primary_streams(data: &[u8]) -> Vec<Vec<u8>> {
    let meta = parse_source_meta(data).unwrap();
    let idat = find_idat_box(data);
    let tiles = meta
        .refs
        .iter()
        .find(|r| r.from == meta.primary_id && r.rtype == "dimg")
        .map(|r| r.to.as_slice())
        .unwrap_or(std::slice::from_ref(&meta.primary_id));
    let mut streams = Vec::new();
    for tile in tiles {
        let loc = meta
            .iloc_entries
            .iter()
            .find(|e| e.item_id == *tile)
            .unwrap();
        let base = match loc.construction_method {
            0 => 0,
            1 => idat.as_ref().expect("missing idat").data_start,
            method => panic!("unsupported construction method {method}"),
        };
        // Remuxing can join split iloc extents without changing the coded tile.
        let mut stream = Vec::new();
        for &(start, len) in &loc.extents {
            let start = base + start as usize;
            stream.extend_from_slice(&data[start..start + len as usize]);
        }
        assert!(!stream.is_empty());
        streams.push(stream);
    }
    assert!(!streams.is_empty());
    streams
}

fn jobs(env: &str) -> BTreeMap<String, Value> {
    let root = PathBuf::from(std::env::var_os(env).expect(env));
    let read = |file| serde_json::from_slice::<Value>(&fs::read(root.join(file)).unwrap()).unwrap();
    let results = read("rust-results.json");
    let jobs = read("jobs.json");
    let mut selected = BTreeMap::new();
    for result in results["results"].as_array().unwrap() {
        if result["success"] == true && result["kind"] != "inspect" {
            if result["id"] == "iphone-3754-portrait::apple-heic-styles3" {
                let pipeline = &result["pipeline"];
                assert_eq!(pipeline["styles3Applied"], true);
                assert_eq!(pipeline["styles3PeopleCount"], 1);
            }
            let job = jobs["jobs"]
                .as_array()
                .unwrap()
                .iter()
                .find(|j| j["id"] == result["id"])
                .unwrap();
            selected.insert(job["id"].as_str().unwrap().to_owned(), job.clone());
        }
    }
    selected
}

fn output(job: &Value) -> PathBuf {
    let path = Path::new(job["output"].as_str().unwrap());
    if job["id"].as_str().unwrap().ends_with("::pvt-src") {
        path.with_extension("pvt").join(path.file_name().unwrap())
    } else {
        path.to_owned()
    }
}

#[test]
#[ignore = "requires two U7b HDR Lab runs"]
fn compare_codec_outputs() {
    let old = jobs("XDREMUX_HDR_BASELINE");
    let new = jobs("XDREMUX_HDR_CANDIDATE");
    assert!(old.keys().eq(new.keys()), "successful jobs differ");
    let mut qualities: BTreeMap<&str, Vec<u64>> = BTreeMap::new();
    let (mut heic, mut motion, mut pvt) = (0, 0, 0);
    for (id, a) in &old {
        let b = &new[id];
        for field in [
            "kind",
            "input",
            "config",
            "movie",
            "target",
            "bundle",
            "jpegQuality",
        ] {
            assert_eq!(a[field], b[field], "{id} {field}");
        }
        if a["kind"] == "pair" {
            let movie = fs::read(a["movie"].as_str().unwrap()).unwrap();
            let paths = [a, b].map(|job| {
                let still = Path::new(job["still"].as_str().unwrap());
                still
                    .with_extension("pvt")
                    .join(still.with_extension("mov").file_name().unwrap())
            });
            assert_ne!(paths[0], paths[1], "{id} same PVT movie path");
            for file in paths {
                assert!(fs::read(file).unwrap() == movie, "{id} MOV");
            }
            pvt += 1;
            continue;
        }
        assert_ne!(output(a), output(b));
        let left = fs::read(output(a)).unwrap();
        let right = fs::read(output(b)).unwrap();
        if a["kind"] == "motion" {
            let movie = fs::read(a["movie"].as_str().unwrap()).unwrap();
            let time = |bytes: &[u8]| {
                let asset = parse_motion_photo(bytes).unwrap().unwrap();
                let v = asset.video_range;
                assert!(
                    bytes[v.start as usize..v.end as usize] == movie,
                    "{id} video"
                );
                asset
                    .presentation_timestamp_us
                    .expect("missing cover timestamp")
            };
            let t = time(&left);
            assert_eq!(t, time(&right), "{id}");
            assert!(left == right, "{id} still or container changed");
            println!("{id} MOV={} bytes cover={t} us", movie.len());
            motion += 1;
        } else if a["config"]["outputContainer"] == "jpeg" {
            let quality = a["config"]["jpegQuality"].as_u64().unwrap();
            let sample = id.split_once("::").unwrap().0;
            qualities.entry(sample).or_default().push(quality);
            let (u, v) = (decode(&left), decode(&right));
            let m = compare(&u, &v);
            println!(
                "{sample} Q{quality} Y={:.8}/{:.8} MAE_Y={:.8} MAE_RGB={:.8} bytes={}/{}",
                m.old_y,
                m.new_y,
                m.y_error,
                m.rgb_error,
                left.len(),
                right.len()
            );
            assert!(u.base.0 == v.base.0, "{id} base drift");
            assert!(u.gain.0 == v.gain.0, "{id} gain drift");
        } else {
            let source = fs::read(a["input"].as_str().unwrap()).unwrap();
            assert!(
                primary_streams(&source) == primary_streams(&right),
                "{id} primary stream"
            );
            assert!(left == right, "{id} HEIC changed");
            heic += 1;
        }
    }
    for (sample, q) in &mut qualities {
        q.sort();
        assert_eq!(*q, [75, 95], "{sample}");
    }
    assert_eq!(qualities.len(), 8);
    assert_eq!(
        (heic, motion, pvt),
        (19, 3, 1),
        "HEIC / Google Motion / PVT"
    );
    println!(
        "matched {heic} HEIC, {motion} Google Motion, {pvt} PVT and {} JPEG pairs",
        qualities.len()
    );
}
