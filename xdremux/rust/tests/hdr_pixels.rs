//! HDR 成品像素级验证：0.4.9 计划 B、C 两项的解码对照。
//!
//! ```sh
//! XDREMUX_HDR_PIXEL_SAMPLES="<原片>[:<原片>…]" \
//!   cargo test -p xdremux-core --test hdr_pixels -- --ignored --nocapture
//! ```
//!
//! 实验室通过 `XDREMUX_HDR_PIXEL_SAMPLES_JSON` 传入 JSON 路径数组。单独运行时，
//! `XDREMUX_HDR_PIXEL_SAMPLES` 使用系统路径分隔符（Windows 为分号）。
//! 每张原片经公开管线生成 Apple 和 OPPO 两种输出。OPPO 的 LHDR、UHDR 原片
//! 还会追加七份只改 Exif 方向的副本（Exif 2 至 8）。验证时比较
//! 原片与成品。两侧都按阅读器的方式转到显示方向：图像项自带 `irot`、`imir` 时以容器
//! 为准，否则用 Exif 方向，两者不叠加。
//!
//! * 主图和增益映射的压缩数据交给 FFmpeg 解码（`XDREMUX_FFMPEG` 可指定路径）；
//! * 增益映射按文件各自声明的参数，在固定的显示余量下用 ISO 21496-1 重建 HDR，
//!   重建和比对不经过转换代码；
//! * 比较转换前后的高光、暗部、色彩、四角增益和亮区位置。
//!
//! 用到的仓库代码只有定位 item 的 `isobmff::parse_source_meta`、读取 OPPO 原片尾部数据的
//! `container::extract_lhdr_from_bytes`，以及定义“原片增益”的 `gainmap::reconstruct` 与
//! `iso21496::build_iso_metadata*`。
//!
//! 可选：`XDREMUX_HDR_PIXEL_REPORT=<路径>` 写出 Markdown 报告，
//! `XDREMUX_HDR_PIXEL_EXIF_VARIANTS=0` 关闭 Exif 方向副本，`XDREMUX_HDR_PIXEL_KEEP=1`
//! 保留生成的文件。

use std::ffi::CString;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use xdremux_core::iso21496::IsoMeta;
use xdremux_core::isobmff::ParsedMeta;

type R<T> = Result<T, String>;
type Chain = Vec<(u8, u8)>;

const APPLE: &str = r#"{"outputMode":"apple"}"#;
const OPPO: &str =
    r#"{"outputMode":"oppo","oppoCompatibility":"tail","oppoCameraTail":"automatic"}"#;
/// Display headrooms to reconstruct at: the two capacities of the original,
/// the geometric mean between them (half weight) and three fixed figures.
fn headrooms(meta: &IsoMeta) -> Vec<f32> {
    let mut out = Vec::new();
    let (low, high) = (meta.hdr_capacity_min.exp2(), meta.hdr_capacity_max.exp2());
    if low > 0.0 {
        out.push(low);
        if high > low {
            out.push((low * high).sqrt());
        }
    }
    if high > 0.0 {
        out.push(high);
    }
    for fixed in [2.0f32, 4.0, 8.0] {
        if !out.iter().any(|h| ((*h - fixed) / fixed).abs() < 0.01) {
            out.push(fixed);
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Container reading
// ---------------------------------------------------------------------------

struct Section<'a> {
    typ: &'a [u8],
    body: usize,
    end: usize,
}

fn sections(data: &[u8], start: usize, end: usize) -> Vec<Section<'_>> {
    let mut out = Vec::new();
    let mut p = start;
    while p + 8 <= end {
        let size = be32(data, p) as usize;
        let typ = &data[p + 4..p + 8];
        let (body, size) = if size == 1 {
            if p + 16 > end {
                break;
            }
            (
                p + 16,
                u64::from_be_bytes(data[p + 8..p + 16].try_into().unwrap()) as usize,
            )
        } else if size == 0 {
            (p + 8, end - p)
        } else {
            (p + 8, size)
        };
        if size < body - p || p.saturating_add(size) > end {
            break;
        }
        out.push(Section {
            typ,
            body,
            end: p + size,
        });
        p += size;
    }
    out
}

fn be32(data: &[u8], at: usize) -> u32 {
    u32::from_be_bytes([data[at], data[at + 1], data[at + 2], data[at + 3]])
}

fn idat_range(data: &[u8]) -> Option<(usize, usize)> {
    for top in sections(data, 0, data.len()) {
        if top.typ == b"meta" {
            for child in sections(data, top.body + 4, top.end) {
                if child.typ == b"idat" {
                    return Some((child.body, child.end));
                }
            }
        }
    }
    None
}

/// The file offset of an item's first extent and its whole payload.
fn item_location(data: &[u8], meta: &ParsedMeta, id: u32) -> R<(usize, Vec<u8>)> {
    let entry = meta
        .iloc_entries
        .iter()
        .find(|e| e.item_id == id)
        .ok_or_else(|| format!("item {id} has no iloc entry"))?;
    let idat = idat_range(data);
    let mut start = None;
    let mut out = Vec::new();
    for (offset, length) in &entry.extents {
        let base = if entry.construction_method == 1 {
            idat.ok_or("an item uses idat but the file has none")?.0
        } else {
            0
        };
        let from = base + *offset as usize;
        let to = from + *length as usize;
        if to > data.len() {
            return Err(format!("item {id} runs past the end of the file"));
        }
        if start.is_none() {
            start = Some(from);
        }
        out.extend_from_slice(&data[from..to]);
    }
    Ok((start.unwrap_or(0), out))
}

fn item_type(meta: &ParsedMeta, id: u32) -> R<&str> {
    meta.items
        .iter()
        .find(|i| i.item_id == id)
        .map(|i| i.itype.as_str())
        .ok_or_else(|| format!("item {id} is not in iinf"))
}

fn properties<'a>(meta: &'a ParsedMeta, id: u32) -> Vec<(&'a str, &'a [u8])> {
    let mut out = Vec::new();
    if let Some(entry) = meta.ipma_entries.iter().find(|e| e.item_id == id) {
        for (index, _essential) in &entry.associations {
            if let Some(prop) = meta.props.iter().find(|p| p.index == *index) {
                out.push((prop.ptype.as_str(), prop.raw.as_slice()));
            }
        }
    }
    out
}

fn ispe_of(meta: &ParsedMeta, id: u32) -> R<(usize, usize)> {
    for (ptype, raw) in properties(meta, id) {
        if ptype == "ispe" && raw.len() >= 20 {
            return Ok((be32(raw, 12) as usize, be32(raw, 16) as usize));
        }
    }
    Err(format!("item {id} has no ispe"))
}

fn hvcc_of(meta: &ParsedMeta, id: u32) -> R<Vec<u8>> {
    for (ptype, raw) in properties(meta, id) {
        if ptype == "hvcC" && raw.len() > 8 {
            return Ok(raw[8..].to_vec());
        }
    }
    Err(format!("item {id} has no hvcC"))
}

/// `irot` and `imir` of an item in association order:
/// `(0, counter-clockwise quarter turns)` or `(1, mirror axis)`, where axis 0
/// exchanges top and bottom and axis 1 exchanges left and right.
fn chain_of(meta: &ParsedMeta, id: u32) -> Chain {
    let mut out = Vec::new();
    for (ptype, raw) in properties(meta, id) {
        if raw.len() < 9 {
            continue;
        }
        if ptype == "irot" {
            out.push((0, raw[8] & 3));
        } else if ptype == "imir" {
            out.push((1, raw[8] & 1));
        }
    }
    out
}

/// The 2×2 matrix a transform chain applies to directions.
fn chain_matrix(chain: &Chain) -> [[i32; 2]; 2] {
    let mut m = [[1i32, 0i32], [0i32, 1i32]];
    for &(kind, value) in chain {
        let t = match (kind, value) {
            (0, 1) => [[0, 1], [-1, 0]],
            (0, 2) => [[-1, 0], [0, -1]],
            (0, 3) => [[0, -1], [1, 0]],
            // `imir` axis 0 exchanges top and bottom, axis 1 left and right.
            (1, 0) => [[1, 0], [0, -1]],
            (1, _) => [[-1, 0], [0, 1]],
            _ => [[1, 0], [0, 1]],
        };
        m = [
            [
                t[0][0] * m[0][0] + t[0][1] * m[1][0],
                t[0][0] * m[0][1] + t[0][1] * m[1][1],
            ],
            [
                t[1][0] * m[0][0] + t[1][1] * m[1][0],
                t[1][0] * m[0][1] + t[1][1] * m[1][1],
            ],
        ];
    }
    m
}

/// The transform a reader applies to an image: what its item declares in the
/// container, or else the Exif orientation. Never both at once.
fn display_transform(chain: &Chain, exif: u16) -> [[i32; 2]; 2] {
    if !chain.is_empty() {
        return chain_matrix(chain);
    }
    match exif {
        2 => [[-1, 0], [0, 1]],
        3 => [[-1, 0], [0, -1]],
        4 => [[1, 0], [0, -1]],
        5 => [[0, 1], [1, 0]],
        6 => [[0, -1], [1, 0]],
        7 => [[0, -1], [-1, 0]],
        8 => [[0, 1], [-1, 0]],
        _ => [[1, 0], [0, 1]],
    }
}

/// Where the TIFF header starts inside an Exif item payload: bare, behind an
/// `Exif\0\0` prefix, or behind a 4-byte offset field and that prefix.
fn tiff_start(payload: &[u8]) -> Option<usize> {
    let order = |at: usize| {
        at + 2 <= payload.len() && (&payload[at..at + 2] == b"II" || &payload[at..at + 2] == b"MM")
    };
    if payload.len() >= 10 && &payload[4..10] == b"Exif\0\0" {
        return Some(10);
    }
    if payload.starts_with(b"Exif\0\0") {
        return Some(6);
    }
    if order(0) {
        return Some(0);
    }
    let offset = u32::from_be_bytes(payload.get(..4)?.try_into().ok()?) as usize;
    (4 + offset >= 8 && order(4 + offset)).then_some(4 + offset)
}

/// The Exif orientation of the primary image, and where the value is stored.
fn exif_orientation(data: &[u8], meta: &ParsedMeta) -> R<(u16, Option<usize>, bool)> {
    let id = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id)
        .ok_or("the file has no Exif item")?;
    let (start, payload) = item_location(data, meta, id)?;
    // A file without usable Exif is treated as upright.
    let Some(tiff) = tiff_start(&payload) else {
        return Ok((1, None, true));
    };
    let little = &payload[tiff..tiff + 2] == b"II";
    let u16at = |at: usize| -> u16 {
        let bytes = [payload[at], payload[at + 1]];
        if little {
            u16::from_le_bytes(bytes)
        } else {
            u16::from_be_bytes(bytes)
        }
    };
    let u32at = |at: usize| -> u32 {
        let bytes = [
            payload[at],
            payload[at + 1],
            payload[at + 2],
            payload[at + 3],
        ];
        if little {
            u32::from_le_bytes(bytes)
        } else {
            u32::from_be_bytes(bytes)
        }
    };
    let ifd = tiff + u32at(tiff + 4) as usize;
    let count = u16at(ifd) as usize;
    for index in 0..count {
        let entry = ifd + 2 + index * 12;
        if entry + 12 > payload.len() {
            break;
        }
        if u16at(entry) == 0x0112 {
            let single_extent = meta
                .iloc_entries
                .iter()
                .find(|e| e.item_id == id)
                .is_some_and(|e| e.extents.len() == 1);
            return Ok((
                u16at(entry + 8),
                single_extent.then_some(start + entry + 8),
                little,
            ));
        }
    }
    Ok((1, None, little))
}

// ---------------------------------------------------------------------------
// Pixels
// ---------------------------------------------------------------------------

/// Interleaved samples in `[0, 1]`, row-major.
#[derive(Clone)]
struct Plane {
    w: usize,
    h: usize,
    c: usize,
    data: Vec<f32>,
}

impl Plane {
    fn new(w: usize, h: usize, c: usize) -> Self {
        Self {
            w,
            h,
            c,
            data: vec![0.0; w * h * c],
        }
    }
    fn at(&self, x: usize, y: usize, channel: usize) -> f32 {
        self.data[(y * self.w + x) * self.c + channel]
    }
    fn put(&mut self, x: usize, y: usize, channel: usize, value: f32) {
        self.data[(y * self.w + x) * self.c + channel] = value;
    }
}

fn remap(
    source: &Plane,
    w: usize,
    h: usize,
    sample: &dyn Fn(usize, usize) -> (usize, usize),
) -> Plane {
    let mut out = Plane::new(w, h, source.c);
    for y in 0..h {
        for x in 0..w {
            let (sx, sy) = sample(x, y);
            for channel in 0..source.c {
                out.data[(y * w + x) * source.c + channel] = source.at(sx, sy, channel);
            }
        }
    }
    out
}

fn rotate_ccw(p: &Plane) -> Plane {
    remap(p, p.h, p.w, &|x, y| (p.w - 1 - y, x))
}

fn rotate_cw(p: &Plane) -> Plane {
    remap(p, p.h, p.w, &|x, y| (y, p.h - 1 - x))
}

fn flip_h(p: &Plane) -> Plane {
    remap(p, p.w, p.h, &|x, y| (p.w - 1 - x, y))
}

fn flip_v(p: &Plane) -> Plane {
    remap(p, p.w, p.h, &|x, y| (x, p.h - 1 - y))
}

fn transpose(p: &Plane) -> Plane {
    remap(p, p.h, p.w, &|x, y| (y, x))
}

fn transverse(p: &Plane) -> Plane {
    remap(p, p.h, p.w, &|x, y| (p.w - 1 - y, p.h - 1 - x))
}

fn apply_chain(plane: Plane, chain: &Chain) -> Plane {
    let mut out = plane;
    for &(kind, value) in chain {
        out = match (kind, value) {
            (0, 1) => rotate_ccw(&out),
            (0, 2) => rotate_ccw(&rotate_ccw(&out)),
            (0, 3) => rotate_cw(&out),
            (1, 0) => flip_v(&out),
            (1, _) => flip_h(&out),
            _ => out,
        };
    }
    out
}

fn apply_exif(plane: Plane, orientation: u16) -> Plane {
    match orientation {
        2 => flip_h(&plane),
        3 => rotate_ccw(&rotate_ccw(&plane)),
        4 => flip_v(&plane),
        5 => transpose(&plane),
        6 => rotate_cw(&plane),
        7 => transverse(&plane),
        8 => rotate_ccw(&plane),
        _ => plane,
    }
}

/// Nearest-neighbour resampling to `w × h`.
fn resample(p: &Plane, w: usize, h: usize) -> Plane {
    if p.w == w && p.h == h {
        return p.clone();
    }
    remap(p, w, h, &|x, y| {
        (
            ((x * p.w + w / 2) / w.max(1)).min(p.w - 1),
            ((y * p.h + h / 2) / h.max(1)).min(p.h - 1),
        )
    })
}

/// A viewable copy of a plane for eyeballing the independent decoder.
fn write_ppm(path: &Path, plane: &Plane) {
    let mut out = Vec::with_capacity(plane.data.len() + 32);
    if plane.c == 1 {
        out.extend_from_slice(format!("P5\n{} {}\n255\n", plane.w, plane.h).as_bytes());
    } else {
        out.extend_from_slice(format!("P6\n{} {}\n255\n", plane.w, plane.h).as_bytes());
    }
    out.extend(
        plane
            .data
            .iter()
            .map(|v| (v.clamp(0.0, 1.0) * 255.0).round() as u8),
    );
    let _ = std::fs::write(path, out);
}

fn mean_rgb(plane: &Plane) -> [f64; 3] {
    let mut sum = [0.0f64; 3];
    if plane.c == 3 {
        for i in 0..plane.data.len() / 3 {
            for channel in 0..3 {
                sum[channel] += f64::from(plane.data[i * 3 + channel]);
            }
        }
        let n = (plane.data.len() / 3).max(1) as f64;
        return sum.map(|v| v / n);
    }
    let n = plane.data.len().max(1) as f64;
    let mean = plane.data.iter().map(|v| f64::from(*v)).sum::<f64>() / n;
    [mean, mean, mean]
}

// ---------------------------------------------------------------------------
// Decoding with FFmpeg
// ---------------------------------------------------------------------------

struct Ffmpeg {
    exe: PathBuf,
}

impl Ffmpeg {
    fn run(
        &self,
        input_format: &str,
        decoder: Option<&str>,
        format: &str,
        input: &[u8],
    ) -> R<Vec<u8>> {
        let mut args: Vec<&str> = vec!["-v", "error", "-f", input_format];
        if let Some(decoder) = decoder {
            args.extend(["-c:v", decoder]);
        }
        args.extend([
            "-i",
            "pipe:0",
            "-frames:v",
            "1",
            "-f",
            "rawvideo",
            "-pix_fmt",
            format,
            "pipe:1",
        ]);
        let mut child = Command::new(&self.exe)
            .args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("cannot start {}: {e}", self.exe.display()))?;
        if let Some(mut stdin) = child.stdin.take() {
            let input = input.to_vec();
            std::thread::spawn(move || {
                let _ = stdin.write_all(&input);
            });
        }
        let mut out = Vec::new();
        child
            .stdout
            .take()
            .unwrap()
            .read_to_end(&mut out)
            .map_err(|e| e.to_string())?;
        let mut err = String::new();
        if let Some(mut stderr) = child.stderr.take() {
            let _ = stderr.read_to_string(&mut err);
        }
        let status = child.wait().map_err(|e| e.to_string())?;
        if !status.success() {
            let message: Vec<&str> = err.lines().take(2).collect();
            return Err(format!("ffmpeg failed: {}", message.join(" | ")));
        }
        Ok(out)
    }
}

struct Coded {
    chroma: u8,
    luma_depth: u8,
    length_size: u8,
    parameter_nals: Vec<Vec<u8>>,
}

/// `h` is the hvcC box body (23-byte header, then the parameter-set arrays).
fn parse_hvcc(h: &[u8]) -> R<Coded> {
    if h.len() < 23 {
        return Err("hvcC is shorter than its header".into());
    }
    let mut parameter_nals = Vec::new();
    let mut p = 23usize;
    for _ in 0..h[22] {
        if p + 3 > h.len() {
            break;
        }
        p += 1;
        let count = u16::from_be_bytes([h[p], h[p + 1]]) as usize;
        p += 2;
        for _ in 0..count {
            if p + 2 > h.len() {
                return Err("an hvcC array ends early".into());
            }
            let length = u16::from_be_bytes([h[p], h[p + 1]]) as usize;
            p += 2;
            if p + length > h.len() {
                return Err("an hvcC parameter set runs past the end of the box".into());
            }
            parameter_nals.push(h[p..p + length].to_vec());
            p += length;
        }
    }
    Ok(Coded {
        chroma: h[16] & 3,
        luma_depth: 8 + (h[17] & 7),
        length_size: (h[21] & 3) + 1,
        parameter_nals,
    })
}

fn annex_b(coded: &Coded, payload: &[u8]) -> R<Vec<u8>> {
    let mut out = Vec::new();
    for nal in &coded.parameter_nals {
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(nal);
    }
    let size = coded.length_size as usize;
    let mut p = 0usize;
    while p + size <= payload.len() {
        let mut length = 0usize;
        for i in 0..size {
            length = (length << 8) | payload[p + i] as usize;
        }
        p += size;
        if p + length > payload.len() {
            return Err("a length-prefixed NAL runs past the end of the item".into());
        }
        if length > 0 {
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&payload[p..p + length]);
        }
        p += length;
    }
    Ok(out)
}

fn pixel_format(coded: &Coded, colour: bool, identity: bool) -> R<&'static str> {
    let depth = coded.luma_depth as usize;
    if identity {
        return Ok(match depth {
            8 => "gbrp",
            10 => "gbrp10le",
            12 => "gbrp12le",
            14 => "gbrp14le",
            _ => "gbrp16le",
        });
    }
    let wide = match depth {
        8 => "",
        10 => "10le",
        12 => "12le",
        14 => "14le",
        16 => "16le",
        _ => return Err(format!("unsupported bit depth {depth}")),
    };
    Ok(match (colour, coded.chroma) {
        // Retain the native coding. Asking FFmpeg for gray16le on a 10-bit
        // source scales the samples to 65535 before we divide by 1023.
        (false, 0) => match depth {
            8 => "gray",
            10 => "gray10le",
            12 => "gray12le",
            14 => "gray14le",
            _ => "gray16le",
        },
        (true, 0) => return Err("a colour read was asked of a monochrome stream".into()),
        (_, 1) if depth == 8 => "yuv420p",
        (_, 2) if depth == 8 => "yuv422p",
        (_, _) if depth == 8 => "yuv444p",
        (_, 1) => match wide {
            "10le" => "yuv420p10le",
            "12le" => "yuv420p12le",
            _ => "yuv420p16le",
        },
        (_, 2) => match wide {
            "10le" => "yuv422p10le",
            "12le" => "yuv422p12le",
            _ => "yuv422p16le",
        },
        (_, _) => match wide {
            "10le" => "yuv444p10le",
            "12le" => "yuv444p12le",
            _ => "yuv444p16le",
        },
    })
}

/// Decode one coded image. With `colour` the plane carries Y, U and V at full
/// resolution; otherwise one channel of luma.
fn decode_coded(
    ff: &Ffmpeg,
    data: &[u8],
    meta: &ParsedMeta,
    id: u32,
    colour: bool,
    identity: bool,
) -> R<Plane> {
    let coded = parse_hvcc(&hvcc_of(meta, id)?)?;
    let (_, payload) = item_location(data, meta, id)?;
    let (width, height) = ispe_of(meta, id)?;
    let format = pixel_format(&coded, colour, identity)?;
    let raw = ff.run("hevc", None, format, &annex_b(&coded, &payload)?)?;
    let sample_bytes = if coded.luma_depth > 8 { 2 } else { 1 };
    // The requested format matches the stream's depth, so FFmpeg writes the
    // codes unshifted (a 10-bit code is 0–1023 in a 16-bit word).
    let max_code = ((1u32 << coded.luma_depth) - 1) as f32;
    let sample = |at: usize| -> f32 {
        if sample_bytes == 2 {
            let v = u16::from_le_bytes([raw[at * 2], raw[at * 2 + 1]]);
            f32::from(v) / max_code
        } else {
            f32::from(raw[at]) / max_code
        }
    };
    let chroma_size = |w: usize, h: usize| -> (usize, usize) {
        match coded.chroma {
            1 => ((w + 1) / 2, (h + 1) / 2),
            2 => ((w + 1) / 2, h),
            3 => (w, h),
            _ => (0, 0),
        }
    };
    let plane_bytes = |w: usize, h: usize| -> usize {
        let luma = sample_bytes * w * h;
        if coded.chroma == 0 {
            return luma;
        }
        let (cw, ch) = chroma_size(w, h);
        luma + 2 * sample_bytes * cw * ch
    };
    let mut coded_height = None;
    for padding in (0..=128).step_by(8) {
        if plane_bytes(width, height + padding) == raw.len() {
            coded_height = Some(height + padding);
            break;
        }
    }
    let coded_height = coded_height.ok_or_else(|| {
        format!(
            "item {id} ({width}x{height}, {}, {format}): FFmpeg returned {} bytes",
            coded.chroma,
            raw.len()
        )
    })?;
    let (chroma_w, chroma_h) = chroma_size(width, coded_height);
    let chroma_offset = sample_bytes * width * coded_height;
    if std::env::var("XDREMUX_DEBUG_YUV").is_ok() {
        let mean = |from: usize, count: usize| {
            (0..count).map(|i| sample(from + i)).sum::<f32>() / count.max(1) as f32
        };
        let range = |from: usize, count: usize| {
            let values: Vec<f32> = (0..count).map(|i| sample(from + i)).collect();
            match (
                values.iter().cloned().reduce(f32::min),
                values.iter().cloned().reduce(f32::max),
            ) {
                (Some(low), Some(high)) => format!(" [{low:.3}–{high:.3}]"),
                _ => String::new(),
            }
        };
        eprintln!(
            "item {id} {format}: raw {} bytes, {width}x{height} coded {} high, chroma {}x{}, Y {:.3}{}, U {:.3}{}, V {:.3}{}",
            raw.len(),
            coded_height,
            chroma_w,
            chroma_h,
            mean(0, width * height),
            range(0, width * height),
            if colour && coded.chroma != 0 { mean(chroma_offset / sample_bytes, chroma_w * chroma_h) } else { 0.0 },
            if colour && coded.chroma != 0 { range(chroma_offset / sample_bytes, chroma_w * chroma_h) } else { String::new() },
            if colour && coded.chroma != 0 { mean(chroma_offset / sample_bytes + chroma_w * chroma_h, chroma_w * chroma_h) } else { 0.0 },
            if colour && coded.chroma != 0 { range(chroma_offset / sample_bytes + chroma_w * chroma_h, chroma_w * chroma_h) } else { String::new() },
        );
    }
    let mut out = Plane::new(width, height, if colour { 3 } else { 1 });
    for y in 0..height {
        for x in 0..width {
            out.put(x, y, 0, sample(y * width + x));
            if colour && coded.chroma != 0 {
                let (cx, cy) = match coded.chroma {
                    1 => (x / 2, y / 2),
                    2 => (x / 2, y),
                    _ => (x, y),
                };
                let at = chroma_offset / sample_bytes + cy * chroma_w + cx;
                out.put(x, y, 1, sample(at));
                out.put(x, y, 2, sample(at + chroma_w * chroma_h));
            }
        }
    }
    Ok(out)
}

fn decode_item(
    ff: &Ffmpeg,
    data: &[u8],
    meta: &ParsedMeta,
    id: u32,
    colour: bool,
    identity: bool,
) -> R<Plane> {
    if item_type(meta, id)? != "grid" {
        return decode_coded(ff, data, meta, id, colour, identity);
    }
    let (_, payload) = item_location(data, meta, id)?;
    // Three layouts occur: Apple and OPPO store an 8-byte compact form in idat
    // (version, flags, rows−1, columns−1, 16-bit width and height); the standard
    // body is 14 bytes; iloc may also point at the whole box.
    let (rows, columns, width, height) = if payload.len() == 8 {
        (
            payload[2] as usize + 1,
            payload[3] as usize + 1,
            u16::from_be_bytes([payload[4], payload[5]]) as usize,
            u16::from_be_bytes([payload[6], payload[7]]) as usize,
        )
    } else {
        let base = if payload.len() > 8 && &payload[4..8] == b"grid" {
            12
        } else {
            4
        };
        if payload.len() < base + 10 {
            return Err(format!("the payload of grid {id} is too short"));
        }
        (
            payload[base] as usize + 1,
            payload[base + 1] as usize + 1,
            be32(&payload, base + 2) as usize,
            be32(&payload, base + 6) as usize,
        )
    };
    let tiles = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == id)
        .map(|r| r.to.clone())
        .ok_or_else(|| format!("grid {id} has no dimg reference"))?;
    if tiles.len() != rows * columns {
        return Err(format!(
            "grid {id} declares {rows}x{columns} tiles but lists {}",
            tiles.len()
        ));
    }
    let channels = if colour { 3 } else { 1 };
    let mut out = Plane::new(width, height, channels);
    // ISO 23008-12 places every tile at (column, row) × the tile size; only
    // tiles in the last column or row may be smaller, and the image is cropped
    // to the declared size. Sharing the size out evenly instead would cut the
    // right and bottom edge off every tile whenever the image is not a whole
    // number of tiles (a 1622 wide image over four 512 tiles loses 107 px per
    // tile and looks squeezed).
    let mut pictures = Vec::with_capacity(tiles.len());
    for tile in &tiles {
        pictures.push(decode_coded(ff, data, meta, *tile, colour, identity)?);
    }
    let tile_width = pictures.iter().map(|p| p.w).max().unwrap_or(0);
    let tile_height = pictures.iter().map(|p| p.h).max().unwrap_or(0);
    if tile_width * columns < width || tile_height * rows < height {
        return Err(format!(
            "grid {id}: {columns}x{rows} tiles of {tile_width}x{tile_height} cannot cover {width}x{height}"
        ));
    }
    for (index, decoded) in pictures.iter().enumerate() {
        let row = index / columns;
        let column = index % columns;
        let x0 = tile_width * column;
        let y0 = tile_height * row;
        let x1 = (x0 + decoded.w).min(width);
        let y1 = (y0 + decoded.h).min(height);
        if x0 >= width || y0 >= height {
            return Err(format!(
                "tile {} sits outside grid {id} ({width}x{height})",
                tiles[index]
            ));
        }
        for y in y0..y1 {
            for x in x0..x1 {
                for channel in 0..channels {
                    out.put(x, y, channel, decoded.at(x - x0, y - y0, channel));
                }
            }
        }
    }
    Ok(out)
}

fn decode_jpeg(ff: &Ffmpeg, jpeg: &[u8], colour: bool) -> R<Plane> {
    let format = if colour { "rgb24" } else { "gray" };
    let raw = ff.run("image2pipe", Some("mjpeg"), format, jpeg)?;
    let channels = if colour { 3 } else { 1 };
    let mut width = 0usize;
    let mut i = 2usize;
    while i + 9 < jpeg.len() {
        if jpeg[i] != 0xFF {
            i += 1;
            continue;
        }
        let marker = jpeg[i + 1];
        let length = u16::from_be_bytes([jpeg[i + 2], jpeg[i + 3]]) as usize;
        if (0xC0..=0xCF).contains(&marker) && ![0xC4, 0xC8, 0xCC].contains(&marker) {
            width = u16::from_be_bytes([jpeg[i + 7], jpeg[i + 8]]) as usize;
            break;
        }
        i += 2 + length;
    }
    if width == 0 || raw.len() % (width * channels) != 0 {
        return Err(format!(
            "the JPEG decodes to {} bytes with a width of {width}",
            raw.len()
        ));
    }
    let mut out = Plane::new(width, raw.len() / (width * channels), channels);
    out.data = raw.iter().map(|&v| f32::from(v) / 255.0).collect();
    Ok(out)
}

// ---------------------------------------------------------------------------
// Gain-map reconstruction (ISO 21496-1)
// ---------------------------------------------------------------------------

fn gain_log2(code: f32, channel: usize, meta: &IsoMeta) -> f32 {
    let pick = |values: &[f32], fallback: f32| values.get(channel).copied().unwrap_or(fallback);
    let gamma = pick(&meta.gamma, 1.0);
    let gamma = if gamma > 0.0 { gamma } else { 1.0 };
    let min = pick(&meta.gain_map_min, 0.0);
    let max = pick(&meta.gain_map_max, 0.0);
    min + (max - min) * code.clamp(0.0, 1.0).powf(1.0 / gamma)
}

fn weight(headroom: f32, meta: &IsoMeta) -> f32 {
    // IsoMeta stores both capacities in stops. Only the display ratio is linear.
    let low = meta.hdr_capacity_min;
    let high = meta.hdr_capacity_max;
    if (high - low).abs() < 1e-6 {
        return if headroom.log2() >= high { 1.0 } else { 0.0 };
    }
    ((headroom.log2() - low) / (high - low)).clamp(0.0, 1.0)
}

fn scene(base_linear: f32, gain: f32, weight: f32, channel: usize, meta: &IsoMeta) -> f32 {
    if meta.base_rendition_is_hdr {
        return base_linear;
    }
    let pick = |values: &[f32], fallback: f32| values.get(channel).copied().unwrap_or(fallback);
    ((base_linear + pick(&meta.offset_sdr, 0.0)) * (weight * gain).exp2()
        - pick(&meta.offset_hdr, 0.0))
    .max(0.0)
}

fn to_linear(value: f32) -> f32 {
    if value <= 0.04045 {
        value / 12.92
    } else {
        ((value + 0.055) / 1.055).powf(2.4)
    }
}

// ---------------------------------------------------------------------------
// The two sides of a comparison
// ---------------------------------------------------------------------------

type Matrix = fn(&[f32; 3]) -> [f32; 3];

struct Gain {
    /// Samples in `[0, 1]`, display orientation.
    plane: Plane,
    meta: IsoMeta,
    /// How an RGB gain map was turned back into R, G and B.
    matrix: &'static str,
}

struct Side {
    /// Non-linear R, G, B in display orientation.
    base: Plane,
    gain: Gain,
    chain: Chain,
    exif: u16,
}

fn main_rgb(yuv: &Plane) -> Plane {
    let mut out = Plane::new(yuv.w, yuv.h, 3);
    for y in 0..yuv.h {
        for x in 0..yuv.w {
            let luma = (yuv.at(x, y, 0) - 16.0 / 255.0) / (219.0 / 255.0);
            let u = (yuv.at(x, y, 1) - 128.0 / 255.0) / (224.0 / 255.0);
            let v = (yuv.at(x, y, 2) - 128.0 / 255.0) / (224.0 / 255.0);
            out.put(x, y, 0, (luma + 1.5748 * v).clamp(0.0, 1.0));
            out.put(x, y, 1, (luma - 0.1873 * u - 0.4681 * v).clamp(0.0, 1.0));
            out.put(x, y, 2, (luma + 1.8556 * u).clamp(0.0, 1.0));
        }
    }
    out
}

/// `colr` and `pixi` of an item, or of its first tile, as hex for the log.
fn colour_properties(meta: &ParsedMeta, id: u32) -> Vec<String> {
    let mut ids = vec![id];
    if let Some(reference) = meta.refs.iter().find(|r| r.rtype == "dimg" && r.from == id) {
        if let Some(first) = reference.to.first() {
            ids.push(*first);
        }
    }
    let mut out = Vec::new();
    for item in ids {
        for (ptype, raw) in properties(meta, item) {
            if matches!(ptype, "colr" | "pixi" | "nclx") {
                out.push(format!(
                    "{ptype} of {item}: {}",
                    raw.iter().map(|b| format!("{b:02x}")).collect::<String>()
                ));
            }
        }
    }
    out
}

fn gbr_to_rgb(planes: &Plane) -> Plane {
    let mut out = Plane::new(planes.w, planes.h, 3);
    for i in 0..planes.data.len() / 3 {
        out.data[i * 3] = planes.data[i * 3 + 2];
        out.data[i * 3 + 1] = planes.data[i * 3];
        out.data[i * 3 + 2] = planes.data[i * 3 + 1];
    }
    out
}

fn yuv_to_rgb(yuv: &Plane, matrix: Matrix) -> Plane {
    let mut out = Plane::new(yuv.w, yuv.h, 3);
    for i in 0..yuv.data.len() / 3 {
        let rgb = matrix(&[yuv.data[i * 3], yuv.data[i * 3 + 1], yuv.data[i * 3 + 2]]);
        for channel in 0..3 {
            out.data[i * 3 + channel] = rgb[channel].clamp(0.0, 1.0);
        }
    }
    out
}

fn rgb(yuv: &[f32; 3], kr: f32, kb: f32, full_range: bool) -> [f32; 3] {
    let (mut y, mut u, mut v) = (yuv[0], yuv[1] - 128.0 / 255.0, yuv[2] - 128.0 / 255.0);
    if !full_range {
        y = (y - 16.0 / 255.0) / (219.0 / 255.0);
        u /= 224.0 / 255.0;
        v /= 224.0 / 255.0;
    }
    let r = y + 2.0 * (1.0 - kr) * v;
    let b = y + 2.0 * (1.0 - kb) * u;
    let g = (y - kr * r - kb * b) / (1.0 - kr - kb);
    [r, g, b]
}

const MATRICES: [(&'static str, Matrix); 6] = [
    ("BT.601 full", |v| rgb(v, 0.299, 0.114, true)),
    ("BT.709 full", |v| rgb(v, 0.2126, 0.0722, true)),
    ("BT.601 limited", |v| rgb(v, 0.299, 0.114, false)),
    ("BT.709 limited", |v| rgb(v, 0.2126, 0.0722, false)),
    ("BT.2020 full", |v| rgb(v, 0.2627, 0.0593, true)),
    ("BT.2020 limited", |v| rgb(v, 0.2627, 0.0593, false)),
];

fn matrix_by_name(name: &str) -> Matrix {
    MATRICES
        .iter()
        .find(|(candidate, _)| *candidate == name)
        .map(|(_, matrix)| *matrix)
        .unwrap_or(MATRICES[1].1)
}

/// The `colr` box of a gain map (or of its first tile).
#[derive(Debug, PartialEq, Eq)]
struct DeclaredColour {
    matrix: u16,
    full_range: bool,
}

/// Parse a complete ISOBMFF `colr` (`nclx`) box:
/// `[0..4]` size, `[4..8]` `"colr"`, `[8..12]` `"nclx"`,
/// `[12..14]` primaries, `[14..16]` transfer, `[16..18]` matrix,
/// `[18]` full_range flag (`0x80`).
fn parse_colr_nclx(raw: &[u8]) -> Option<DeclaredColour> {
    (raw.len() >= 19 && raw[4..8] == *b"colr" && raw[8..12] == *b"nclx").then(|| DeclaredColour {
        matrix: u16::from_be_bytes([raw[16], raw[17]]),
        full_range: raw[18] & 0x80 != 0,
    })
}

fn declared_colour(meta: &ParsedMeta, gain_id: u32) -> Option<DeclaredColour> {
    let mut ids = vec![gain_id];
    if let Some(reference) = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == gain_id)
    {
        if let Some(first) = reference.to.first() {
            ids.push(*first);
        }
    }
    ids.iter().find_map(|item| {
        properties(meta, *item)
            .iter()
            .find_map(|(_, raw)| parse_colr_nclx(raw))
    })
}

/// The name of the conversion a reader that follows `colr` applies. An
/// unspecified matrix (2) is read as BT.601.
fn conversion_name(declared: &DeclaredColour) -> Option<&'static str> {
    Some(match (declared.matrix, declared.full_range) {
        (0, _) => "G/B/R planes",
        (1, true) => "BT.709 full",
        (1, false) => "BT.709 limited",
        (9, true) => "BT.2020 full",
        (9, false) => "BT.2020 limited",
        (2 | 5 | 6, true) => "BT.601 full",
        (2 | 5 | 6, false) => "BT.601 limited",
        _ => return None,
    })
}

/// `chroma_format_idc` of the gain map's coded samples, read from the first
/// tile's `hvcC`.
fn gain_coded_chroma(meta: &ParsedMeta, gain_id: u32) -> Option<u8> {
    let first = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == gain_id)
        .and_then(|r| r.to.first())?;
    parse_hvcc(&hvcc_of(meta, *first).ok()?)
        .ok()
        .map(|coded| coded.chroma)
}

/// A one-channel description repeated for three channels.
fn widen(meta: &IsoMeta) -> IsoMeta {
    let mut meta = meta.clone();
    for field in [
        &mut meta.gain_map_min,
        &mut meta.gain_map_max,
        &mut meta.gamma,
        &mut meta.offset_sdr,
        &mut meta.offset_hdr,
    ] {
        if field.len() == 1 {
            *field = vec![field[0]; 3];
        }
    }
    meta.channel_count = meta.channel_count.max(3);
    meta
}

/// The gain map an ISO file declares, brought to display orientation.
///
/// `follow` reads an RGB gain map with the matrix its `colr` box declares,
/// which is what a reader that trusts the file does. Without it the matrix
/// that best matches `reference` is used, which shows what the samples
/// really are. `force_colour` reads a map that declares one channel as RGB.
fn iso_gain(
    ff: &Ffmpeg,
    data: &[u8],
    meta: &ParsedMeta,
    reference: Option<&Gain>,
    follow: bool,
    force_colour: bool,
) -> R<Gain> {
    let tmap = meta
        .items
        .iter()
        .find(|i| i.itype == "tmap")
        .map(|i| i.item_id)
        .ok_or("the file has no tone map item")?;
    let (_, payload) = item_location(data, meta, tmap)?;
    let iso_meta = xdremux_core::iso21496::parse_heif_tmap_payload(&payload)?;
    let gain_id = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == tmap)
        .map(|r| r.to[1])
        .ok_or("the tone map has no dimg reference")?;
    let exif = exif_orientation(data, meta)?.0;
    // A reader turns an image by the transform its item declares. Only when the
    // primary declares none does the Exif orientation stand in for both images.
    // iPhone files state one rotation twice, as `irot` and as Exif, and the
    // container is what counts there, so the two are never combined.
    let exif_applies = chain_of(meta, meta.primary_id).is_empty() && exif != 1;
    let declared = declared_colour(meta, gain_id);
    let declared_name = declared.as_ref().and_then(conversion_name);
    let colour = iso_meta.channel_count == 3 || force_colour;
    // A matrix of 0 stores G, B and R in the three planes.
    let identity = colour && declared.as_ref().is_some_and(|d| d.matrix == 0);
    if std::env::var("XDREMUX_DEBUG_YUV").is_ok() {
        eprintln!(
            "gain item {gain_id}: {} channels{}{}, coded chroma {:?}, {}",
            iso_meta.channel_count,
            if force_colour { " read as RGB" } else { "" },
            declared
                .as_ref()
                .map(|d| format!(", declared {:?}", conversion_name(d)))
                .unwrap_or_default(),
            gain_coded_chroma(meta, gain_id),
            colour_properties(meta, gain_id).join(", ")
        );
    }
    let stored = decode_item(ff, data, meta, gain_id, colour, identity)?;
    let oriented = apply_chain(stored, &chain_of(meta, gain_id));
    let oriented = if exif_applies {
        apply_exif(oriented, exif)
    } else {
        oriented
    };
    if !colour {
        // A reader that follows a limited-range declaration rescales luma.
        let plane = if declared.as_ref().is_some_and(|d| !d.full_range) {
            let mut plane = oriented;
            for value in &mut plane.data {
                *value = ((*value - 16.0 / 255.0) / (219.0 / 255.0)).clamp(0.0, 1.0);
            }
            plane
        } else {
            oriented
        };
        return Ok(Gain {
            plane,
            meta: iso_meta,
            matrix: "单通道亮度",
        });
    }
    if identity {
        return Ok(Gain {
            plane: gbr_to_rgb(&oriented),
            meta: iso_meta,
            matrix: "G/B/R planes",
        });
    }
    // The matrix whose result matches the original best (lowest MAE; Pearson
    // correlation alone is scale/offset invariant and cannot tell full from
    // limited range).
    let best_fit = |reference: &Gain| -> &'static str {
        let size = (
            256usize,
            256usize * reference.plane.h / reference.plane.w.max(1),
        );
        let other = resample(&reference.plane, size.0, size.1.max(1));
        let mut best = MATRICES[0].0;
        let mut best_mae = f64::MAX;
        for (candidate, matrix) in MATRICES {
            let plane = resample(&yuv_to_rgb(&oriented, matrix), size.0, size.1.max(1));
            let n = (plane.w * plane.h * 3).max(1) as f64;
            let mut sum = 0.0f64;
            for i in 0..plane.w * plane.h {
                for c in 0..3 {
                    let a = other.data[i * other.c + (c % other.c)] as f64;
                    let b = plane.data[i * 3 + c] as f64;
                    sum += (a - b).abs();
                }
            }
            let mae = sum / n;
            if mae < best_mae {
                best_mae = mae;
                best = candidate;
            }
        }
        best
    };
    let name = match (follow, declared_name, reference) {
        (true, Some(name), _) => name,
        (_, _, Some(reference)) => best_fit(reference),
        _ => MATRICES[1].0,
    };
    Ok(Gain {
        plane: yuv_to_rgb(&oriented, matrix_by_name(name)),
        meta: if force_colour {
            widen(&iso_meta)
        } else {
            iso_meta
        },
        matrix: name,
    })
}

/// The same output read the other way when its declaration leaves room for
/// two readings: a one-channel description over a coded colour image, or a
/// declared matrix that is not the one the samples follow.
fn alternative_reading(
    ff: &Ffmpeg,
    data: &[u8],
    reference: &Gain,
    primary: &Gain,
) -> R<Option<Gain>> {
    if reference.plane.c != 3 {
        return Ok(None);
    }
    let meta = xdremux_core::isobmff::parse_source_meta(data)?;
    let tmap = meta
        .items
        .iter()
        .find(|i| i.itype == "tmap")
        .map(|i| i.item_id)
        .ok_or("the file has no tone map item")?;
    let gain_id = meta
        .refs
        .iter()
        .find(|r| r.rtype == "dimg" && r.from == tmap)
        .map(|r| r.to[1])
        .ok_or("the tone map has no dimg reference")?;
    if primary.meta.channel_count == 1 {
        // Only a coded colour image can be read per channel.
        if gain_coded_chroma(&meta, gain_id) == Some(0) {
            return Ok(None);
        }
        return iso_gain(ff, data, &meta, Some(reference), false, true).map(Some);
    }
    let best = iso_gain(ff, data, &meta, Some(reference), false, false)?;
    Ok((best.matrix != primary.matrix).then_some(best))
}

/// The gain map an OPPO original carries, in display orientation.
fn vendor_gain(ff: &Ffmpeg, data: &[u8]) -> R<Option<Gain>> {
    let Ok(extracted) = xdremux_core::container::extract_lhdr_from_bytes(data) else {
        return Ok(None);
    };
    let meta = xdremux_core::isobmff::parse_source_meta(data)?;
    let chain = chain_of(&meta, meta.primary_id);
    let exif = exif_orientation(data, &meta)?.0;
    let oriented = |plane: Plane| {
        let plane = apply_chain(plane, &chain);
        if chain.is_empty() && exif != 1 {
            apply_exif(plane, exif)
        } else {
            plane
        }
    };
    if let Some(jpeg) = extracted.gainmap_data.as_deref() {
        return Ok(Some(Gain {
            plane: oriented(decode_jpeg(ff, jpeg, true)?),
            meta: xdremux_core::iso21496::build_iso_metadata_from_uhdr(&extracted.meta_floats)?,
            matrix: "JPEG RGB",
        }));
    }
    if let Some(jpeg) = extracted.mask_data.as_deref() {
        let mask = decode_jpeg(ff, jpeg, false)?;
        let edr = xdremux_core::edr::edr_scale_calculator(&extracted.meta_floats);
        let version = extracted.meta_floats.first().copied().unwrap_or(3.0);
        let bytes: Vec<u8> = mask
            .data
            .iter()
            .map(|v| (v * 255.0).round() as u8)
            .collect();
        let luma = xdremux_core::gainmap::reconstruct(&bytes, mask.w, mask.h, mask.w, edr, version);
        let mut plane = Plane::new(mask.w, mask.h, 1);
        plane.data = luma.iter().map(|&v| f32::from(v) / 255.0).collect();
        return Ok(Some(Gain {
            plane: oriented(plane),
            meta: xdremux_core::iso21496::build_iso_metadata(edr),
            matrix: "knee reconstruction",
        }));
    }
    Ok(None)
}

fn side_of(
    ff: &Ffmpeg,
    data: &[u8],
    vendor: bool,
    reference: Option<&Gain>,
    step: usize,
) -> R<Side> {
    let meta = xdremux_core::isobmff::parse_source_meta(data)?;
    let chain = chain_of(&meta, meta.primary_id);
    let exif = exif_orientation(data, &meta)?.0;
    let yuv = decode_item(ff, data, &meta, meta.primary_id, true, false)?;
    let rgb = main_rgb(&yuv);
    drop(yuv);
    let oriented = if chain.is_empty() && exif != 1 {
        apply_exif(rgb, exif)
    } else {
        apply_chain(rgb, &chain)
    };
    let base = resample(&oriented, oriented.w / step, oriented.h / step);
    let gain = if vendor {
        match vendor_gain(ff, data)? {
            Some(gain) => gain,
            None => iso_gain(ff, data, &meta, reference, true, false)?,
        }
    } else {
        iso_gain(ff, data, &meta, reference, true, false)?
    };
    Ok(Side {
        base,
        gain,
        chain,
        exif,
    })
}

// ---------------------------------------------------------------------------
// Measurements
// ---------------------------------------------------------------------------

/// Pearson correlation between every pair of channels of two planes.
fn correlation(a: &Plane, b: &Plane) -> Vec<Vec<f64>> {
    let w = a.w.min(b.w);
    let h = a.h.min(b.h);
    let mut out = vec![vec![0.0; b.c]; a.c];
    for ca in 0..a.c {
        for cb in 0..b.c {
            let (mut sa, mut sb, mut saa, mut sbb, mut sab) = (0.0, 0.0, 0.0, 0.0, 0.0);
            let mut n = 0.0;
            for y in 0..h {
                for x in 0..w {
                    let va = a.at(x, y, ca) as f64;
                    let vb = b.at(x, y, cb) as f64;
                    sa += va;
                    sb += vb;
                    saa += va * va;
                    sbb += vb * vb;
                    sab += va * vb;
                    n += 1.0;
                }
            }
            let cov = sab - sa * sb / n;
            let va = saa - sa * sa / n;
            let vb = sbb - sb * sb / n;
            out[ca][cb] = if va > 0.0 && vb > 0.0 {
                cov / (va * vb).sqrt()
            } else {
                0.0
            };
        }
    }
    out
}

#[derive(Debug)]
struct GainDiff {
    /// Original channel → output channel.
    correlation: Vec<Vec<f64>>,
    mean: f64,
    p999: f64,
    max: f64,
    /// Centre of the brightest gain, in fractions of width and height.
    bright_reference: [f64; 2],
    bright_output: [f64; 2],
    /// An output channel follows a different original channel than its own.
    swapped: bool,
}

/// The original channel an output channel corresponds to: a monochrome gain
/// map may be written out as three identical channels.
fn source_channel(output_channel: usize, source_channels: usize) -> usize {
    if source_channels == 1 {
        0
    } else {
        output_channel
    }
}

fn gain_comparison(reference: &Gain, output: &Gain) -> GainDiff {
    let width = 512usize;
    let height = (width * reference.plane.h / reference.plane.w.max(1)).max(1);
    let a = resample(&reference.plane, width, height);
    let b = resample(&output.plane, width, height);
    let correlation = correlation(&a, &b);
    let mut differences = Vec::with_capacity(width * height * b.c);
    for i in 0..width * height {
        for channel in 0..b.c {
            let source = source_channel(channel, a.c);
            let va = gain_log2(a.data[i * a.c + source], source, &reference.meta);
            let vb = gain_log2(b.data[i * b.c + channel], channel, &output.meta);
            differences.push(f64::from((va - vb).abs()));
        }
    }
    let mean = differences.iter().sum::<f64>() / differences.len().max(1) as f64;
    let max = differences.iter().cloned().fold(0.0, f64::max);
    differences.sort_by(|x, y| x.partial_cmp(y).unwrap());
    let p999 = differences
        .get(((differences.len() as f64 * 0.999) as usize).min(differences.len() - 1))
        .copied()
        .unwrap_or(0.0);
    // Brightest area: everything above half the gain that 99% of the pixels
    // stay below. Use luma across RGB channels when `plane.c == 3` so a
    // 3-channel RGB source and a 1-channel luma output are measured on the
    // same luminance field (comparing source Red alone against output Luma
    // shifts the centroid on coloured highlights without any spatial offset).
    let centre = |plane: &Plane, meta: &IsoMeta| -> [f64; 2] {
        let luma_at = |x: usize, y: usize| -> f32 {
            if plane.c >= 3 {
                let r = gain_log2(plane.at(x, y, 0), 0, meta);
                let g = gain_log2(plane.at(x, y, 1), 1, meta);
                let b = gain_log2(plane.at(x, y, 2), 2, meta);
                0.299 * r + 0.587 * g + 0.114 * b
            } else {
                gain_log2(plane.at(x, y, 0), 0, meta)
            }
        };
        let mut levels: Vec<f32> = (0..height)
            .flat_map(|y| (0..width).map(move |x| luma_at(x, y)))
            .collect();
        levels.sort_by(|x, y| x.partial_cmp(y).unwrap());
        let level = levels[(levels.len() - 1) * 99 / 100] * 0.5;
        let mut sum = [0.0f64; 2];
        let mut n = 0usize;
        if level <= 0.0 {
            return [0.5, 0.5];
        }
        for y in 0..height {
            for x in 0..width {
                if luma_at(x, y) >= level {
                    sum[0] += x as f64;
                    sum[1] += y as f64;
                    n += 1;
                }
            }
        }
        if n == 0 {
            return [0.5, 0.5];
        }
        [
            sum[0] / n as f64 / width as f64,
            sum[1] / n as f64 / height as f64,
        ]
    };
    let swapped = a.c == 3
        && b.c == 3
        && (0..3).any(|channel| {
            (0..3).filter(|source| *source != channel).any(|source| {
                correlation[source][channel] >= 0.99
                    && correlation[source][channel] > correlation[channel][channel] + 0.05
            })
        });
    GainDiff {
        correlation,
        mean,
        p999,
        max,
        bright_reference: centre(&a, &reference.meta),
        bright_output: centre(&b, &output.meta),
        swapped,
    }
}

#[derive(Default)]
struct SceneStats {
    mean: f64,
    p999: f64,
    max: f64,
    /// Brightest rebuilt sample where the original stays black.
    black_lift: f64,
    /// Mean scene value of the bright base pixels on both sides.
    highlight: (f64, f64),
    highlight_count: usize,
    /// Mean scene value of the dark base pixels on both sides.
    shadow: (f64, f64),
    shadow_count: usize,
    /// Largest difference between the two sides in a colour's share of a highlight.
    colour_share: f64,
    corners: (Vec<f64>, Vec<f64>),
}

fn scene_stats(reference: &Side, output: &Side, headroom: f32) -> SceneStats {
    let base = &reference.base;
    let (ga, gb) = (&reference.gain, &output.gain);
    let (wr, wo) = (weight(headroom, &ga.meta), weight(headroom, &gb.meta));
    let mut deltas: Vec<f64> = Vec::with_capacity(base.w * base.h * 3);
    let (mut hi, mut hi_out, mut hi_n) = (0.0, 0.0, 0usize);
    let (mut lo, mut lo_out, mut lo_n) = (0.0, 0.0, 0usize);
    let mut share = ([0.0f64; 3], [0.0f64; 3]);
    // Relative error is meaningless where the original is black: a rebuilt
    // value of a thousandth against zero would read as ten stops. Such samples
    // are measured by how far the output lifts black instead.
    const VISIBLE: f64 = 1e-3;
    const BLACK: f64 = 1e-4;
    let mut black_lift = 0.0f64;
    for y in 0..base.h {
        for x in 0..base.w {
            let (ax, ay) = (x * ga.plane.w / base.w, y * ga.plane.h / base.h);
            let (bx, by) = (x * gb.plane.w / base.w, y * gb.plane.h / base.h);
            let mut peak: f32 = 0.0;
            let mut values = ([0.0; 3], [0.0; 3]);
            for channel in 0..3 {
                let linear = to_linear(base.at(x, y, channel));
                peak = peak.max(linear);
                let ca = if ga.plane.c == 1 { 0 } else { channel };
                let cb = if gb.plane.c == 1 { 0 } else { channel };
                values.0[channel] = f64::from(scene(
                    linear,
                    gain_log2(ga.plane.at(ax, ay, ca), ca, &ga.meta),
                    wr,
                    ca,
                    &ga.meta,
                ));
                values.1[channel] = f64::from(scene(
                    linear,
                    gain_log2(gb.plane.at(bx, by, cb), cb, &gb.meta),
                    wo,
                    cb,
                    &gb.meta,
                ));
                if values.0[channel].max(values.1[channel]) >= VISIBLE {
                    // Percentiles and means must include darkening and brightening equally.
                    let ratio = (values.1[channel] + 1e-6) / (values.0[channel] + 1e-6);
                    deltas.push(ratio.log2().abs());
                }
                if values.0[channel] < BLACK {
                    black_lift = black_lift.max(values.1[channel]);
                }
            }
            if peak >= 0.5 {
                hi_n += 1;
                hi += values.0.iter().sum::<f64>();
                hi_out += values.1.iter().sum::<f64>();
                for channel in 0..3 {
                    share.0[channel] += values.0[channel];
                    share.1[channel] += values.1[channel];
                }
            } else if peak <= 0.02 {
                lo_n += 1;
                lo += values.0.iter().sum::<f64>();
                lo_out += values.1.iter().sum::<f64>();
            }
        }
    }
    deltas.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let total = |s: [f64; 3]| s.iter().sum::<f64>().max(1e-9);
    let colour_share = (0..3)
        .map(|c| (share.0[c] / total(share.0) - share.1[c] / total(share.1)).abs())
        .fold(0.0, f64::max);
    SceneStats {
        mean: deltas.iter().sum::<f64>() / deltas.len().max(1) as f64,
        p999: deltas
            .get((deltas.len() as f64 * 0.999) as usize)
            .copied()
            .unwrap_or(0.0),
        max: deltas.last().copied().unwrap_or(0.0),
        highlight: (
            hi / (hi_n.max(1) * 3) as f64,
            hi_out / (hi_n.max(1) * 3) as f64,
        ),
        shadow: (
            lo / (lo_n.max(1) * 3) as f64,
            lo_out / (lo_n.max(1) * 3) as f64,
        ),
        black_lift,
        highlight_count: hi_n,
        shadow_count: lo_n,
        colour_share,
        corners: (corners(&reference.gain), corners(&output.gain)),
    }
}

fn corners(gain: &Gain) -> Vec<f64> {
    let p = &gain.plane;
    [(0, 0), (p.w - 1, 0), (0, p.h - 1), (p.w - 1, p.h - 1)]
        .iter()
        .map(|&(x, y)| {
            (0..p.c)
                .map(|channel| f64::from(gain_log2(p.at(x, y, channel), channel, &gain.meta)))
                .sum::<f64>()
                / p.c.max(1) as f64
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Running the conversion and the whole comparison
// ---------------------------------------------------------------------------

fn convert(input: &Path, output: &Path, config: &str) -> R<()> {
    let text = |path: &Path| CString::new(path.to_string_lossy().as_bytes()).map_err(|_| "path");
    let (input_text, output_text) = (text(input)?, text(output)?);
    let config_text = CString::new(config).map_err(|_| "config")?;
    let pointer = xdremux_core::xdremux_convert_pipeline(
        input_text.as_ptr(),
        output_text.as_ptr(),
        config_text.as_ptr(),
        0,
    );
    if pointer.is_null() {
        return Err("the conversion returned no report".into());
    }
    let report = unsafe {
        std::ffi::CStr::from_ptr(pointer)
            .to_string_lossy()
            .into_owned()
    };
    unsafe { xdremux_core::xdremux_free_string(pointer) };
    let value: serde_json::Value = serde_json::from_str(&report).map_err(|e| e.to_string())?;
    if value["success"] != serde_json::Value::Bool(true) {
        return Err(format!(
            "the conversion failed: {}",
            value["errorMessage"]
                .as_str()
                .unwrap_or("without a message")
        ));
    }
    Ok(())
}

/// Fields of two parameter sets that differ by more than the file can encode.
/// A monochrome gain map written out as three channels must repeat its values.
fn params_match(a: &IsoMeta, b: &IsoMeta) -> Vec<String> {
    let mut out = Vec::new();
    // One entry and three equal entries describe the same map; compare per
    // channel after repeating a single value.
    let fields: [(&str, &Vec<f32>, &Vec<f32>); 5] = [
        ("gamma", &a.gamma, &b.gamma),
        ("gain_map_min", &a.gain_map_min, &b.gain_map_min),
        ("gain_map_max", &a.gain_map_max, &b.gain_map_max),
        ("offset_sdr", &a.offset_sdr, &b.offset_sdr),
        ("offset_hdr", &a.offset_hdr, &b.offset_hdr),
    ];
    for (name, left, right) in fields {
        for channel in 0..left.len().max(right.len()).max(1) {
            let l = left.get(channel).or(left.first()).copied().unwrap_or(0.0);
            let r = right.get(channel).or(right.first()).copied().unwrap_or(0.0);
            if (l - r).abs() > 2e-3 {
                out.push(format!("{name}[{channel}] {l:.4} → {r:.4}"));
            }
        }
    }
    // `scale` is the vendor's display headroom figure; the ISO formula does
    // not read it, so it is reported but not compared.
    for (name, l, r) in [
        ("hdr_capacity_min", a.hdr_capacity_min, b.hdr_capacity_min),
        ("hdr_capacity_max", a.hdr_capacity_max, b.hdr_capacity_max),
    ] {
        if (l - r).abs() > 2e-3 {
            out.push(format!("{name} {l:.4} → {r:.4}"));
        }
    }
    if a.base_rendition_is_hdr != b.base_rendition_is_hdr {
        out.push("base_rendition_is_hdr differs".into());
    }
    out
}

/// Where `iloc` stores the first extent of an item.
struct ExtentField {
    offset_at: usize,
    offset_width: usize,
    length_at: usize,
    length_width: usize,
    base: usize,
}

fn first_extent_field(data: &[u8], item: u32) -> R<ExtentField> {
    let mut read = |at: &mut usize, width: usize| -> u64 {
        let mut value = 0u64;
        for _ in 0..width {
            value = (value << 8) | u64::from(data[*at]);
            *at += 1;
        }
        value
    };
    for top in sections(data, 0, data.len()) {
        if top.typ != b"meta" {
            continue;
        }
        for child in sections(data, top.body + 4, top.end) {
            if child.typ != b"iloc" {
                continue;
            }
            let version = data[child.body];
            let offset_width = usize::from(data[child.body + 1] >> 4);
            let length_width = usize::from(data[child.body + 1] & 15);
            let base_width = usize::from(data[child.body + 2] >> 4);
            let index_width = usize::from(data[child.body + 2] & 15);
            let mut at = child.body + 4;
            let count = read(&mut at, if version < 2 { 2 } else { 4 });
            for _ in 0..count {
                let id = read(&mut at, if version < 2 { 2 } else { 4 }) as u32;
                if version >= 1 {
                    read(&mut at, 2);
                }
                read(&mut at, 2);
                let base = read(&mut at, base_width) as usize;
                let extents = read(&mut at, 2);
                for _ in 0..extents {
                    if version >= 1 && index_width > 0 {
                        read(&mut at, index_width);
                    }
                    let offset_at = at;
                    read(&mut at, offset_width);
                    let length_at = at;
                    read(&mut at, length_width);
                    if id == item {
                        return Ok(ExtentField {
                            offset_at,
                            offset_width,
                            length_at,
                            length_width,
                            base,
                        });
                    }
                }
            }
        }
    }
    Err("the file has no iloc entry for the Exif item".into())
}

fn write_iloc_number(data: &mut [u8], at: usize, width: usize, value: usize) -> R<()> {
    if width == 0 || width > 8 {
        return Err("the iloc box cannot address an appended Exif item".into());
    }
    let mut value = (value as u64).to_be_bytes();
    for index in 0..width {
        data[at + index] = value[8 - width + index];
    }
    Ok(())
}

/// Gives the primary image an Exif orientation. A file that already carries
/// the tag has it overwritten; otherwise the tag is added to IFD0 and the
/// larger Exif is appended to the file in a `free` box, the `iloc` entry
/// following it.
fn patch_exif(data: &mut Vec<u8>, meta: &ParsedMeta, orientation: u16) -> R<()> {
    let (_, at, little) = exif_orientation(data, meta)?;
    if let Some(at) = at {
        write_number(&mut data[at..at + 2], usize::from(orientation), little);
        return Ok(());
    }
    let id = meta
        .items
        .iter()
        .find(|i| i.itype == "Exif")
        .map(|i| i.item_id)
        .ok_or("the file has no Exif item")?;
    let (_, original) = item_location(data, meta, id)?;
    let tiff_at = tiff_start(&original).ok_or("the Exif item has no TIFF header")?;
    let tiff = &original[tiff_at..];
    if tiff.len() < 14 {
        return Err("the Exif item is empty".into());
    }
    let read = |bytes: &[u8]| read_number(bytes, little);
    let ifd = read(&tiff[4..8]);
    let count = read(&tiff[ifd..ifd + 2]);
    let insert = ifd + 2 + count * 12;
    if insert + 4 > tiff.len() {
        return Err("the Exif directory is truncated".into());
    }
    let mut larger = tiff.to_vec();
    let mut entry = [0u8; 12];
    write_number(&mut entry[0..2], 0x0112, little);
    write_number(&mut entry[2..4], 3, little);
    write_number(&mut entry[4..8], 1, little);
    write_number(&mut entry[8..10], usize::from(orientation), little);
    larger.splice(insert..insert, entry);
    write_number(&mut larger[ifd..ifd + 2], count + 1, little);
    // TIFF offsets are counted from its header, so the ones pointing past the
    // inserted entry move with it: the next directory and the sub-directories.
    let moved = insert + 12;
    let mut pointers: Vec<usize> = (0..count)
        .filter_map(|index| {
            let at = ifd + 2 + index * 12;
            matches!(
                read_number(&larger[at..at + 2], little),
                0x8769 | 0x8825 | 0xA005
            )
            .then_some(at + 8)
        })
        .collect();
    pointers.push(moved);
    for at in pointers {
        let target = read_number(&larger[at..at + 4], little);
        if target >= moved {
            write_number(&mut larger[at..at + 4], target + 12, little);
        }
    }

    let mut payload = original[..tiff_at].to_vec();
    payload.extend_from_slice(&larger);
    let field = first_extent_field(data, id)?;
    let start = data.len() + 8;
    let mut header = Vec::with_capacity(8);
    header.extend_from_slice(&((payload.len() + 8) as u32).to_be_bytes());
    header.extend_from_slice(b"free");
    data.extend_from_slice(&header);
    data.extend_from_slice(&payload);
    write_iloc_number(
        data,
        field.offset_at,
        field.offset_width,
        start - field.base,
    )?;
    write_iloc_number(data, field.length_at, field.length_width, payload.len())
}

/// An unsigned number in the byte order the file's TIFF header declares.
fn read_number(bytes: &[u8], little: bool) -> usize {
    let ordered: Vec<u8> = if little {
        bytes.iter().rev().copied().collect()
    } else {
        bytes.to_vec()
    };
    ordered
        .iter()
        .fold(0usize, |value, byte| (value << 8) | usize::from(*byte))
}

fn write_number(bytes: &mut [u8], value: usize, little: bool) {
    let width = bytes.len();
    for (index, slot) in bytes.iter_mut().enumerate() {
        let shift = 8 * if little { index } else { width - 1 - index };
        *slot = (value >> shift) as u8;
    }
}

fn same_plane(a: &Plane, b: &Plane) -> f32 {
    if a.w != b.w || a.h != b.h || a.c != b.c || a.data.len() != b.data.len() {
        return f32::INFINITY;
    }
    a.data
        .iter()
        .zip(&b.data)
        .map(|(x, y)| (x - y).abs())
        .fold(0.0, f32::max)
}

fn relative(a: f64, b: f64) -> f64 {
    (a - b).abs() / a.abs().max(1e-6)
}

fn compare(
    ff: &Ffmpeg,
    source: &[u8],
    output: &[u8],
    report: &mut Vec<(String, Option<bool>, String)>,
    dump: Option<(&Path, &str)>,
) -> R<()> {
    let reference = side_of(ff, source, true, None, 4).map_err(|e| format!("原片：{e}"))?;
    let converted =
        side_of(ff, output, false, Some(&reference.gain), 4).map_err(|e| format!("成品：{e}"))?;
    if let Some((dir, stem)) = dump {
        write_ppm(
            &dir.join(format!("{stem}-base-source.ppm")),
            &reference.base,
        );
        write_ppm(
            &dir.join(format!("{stem}-base-output.ppm")),
            &converted.base,
        );
        write_ppm(
            &dir.join(format!("{stem}-gain-source.ppm")),
            &reference.gain.plane,
        );
        write_ppm(
            &dir.join(format!("{stem}-gain-output.ppm")),
            &converted.gain.plane,
        );
    }
    let reference_mean = mean_rgb(&reference.base);
    let mut push = |name: &str, passed: bool, detail: String| {
        println!(
            "  {} {name} — {detail}",
            if passed { "ok  " } else { "FAIL" }
        );
        report.push((name.to_owned(), Some(passed), detail));
    };
    let difference = same_plane(&reference.base, &converted.base);
    push(
        "主图解码",
        difference == 0.0,
        if difference.is_finite() {
            format!(
                "{}×{}，逐像素{}，平均 RGB {:.3}/{:.3}/{:.3}",
                reference.base.w,
                reference.base.h,
                if difference == 0.0 {
                    "相同".to_owned()
                } else {
                    format!("最大差 {difference}")
                },
                reference_mean[0],
                reference_mean[1],
                reference_mean[2]
            )
        } else {
            "两侧的主图尺寸不同".into()
        },
    );
    push(
        "方向声明",
        display_transform(&reference.chain, reference.exif)
            == display_transform(&converted.chain, converted.exif),
        format!(
            "显示方向 {:?}；原片 irot/imir={:?} Exif={} → 成品 {:?} Exif={}",
            display_transform(&reference.chain, reference.exif),
            reference.chain,
            reference.exif,
            converted.chain,
            converted.exif
        ),
    );
    let differences = params_match(&reference.gain.meta, &converted.gain.meta);
    push(
        "增益参数",
        differences.is_empty(),
        if differences.is_empty() {
            let meta = &converted.gain.meta;
            format!(
                "{} 通道，capacity {}–{}，gamma {}，gain {}–{}",
                meta.channel_count,
                meta.hdr_capacity_min,
                meta.hdr_capacity_max,
                join(&meta.gamma),
                join(&meta.gain_map_min),
                join(&meta.gain_map_max)
            )
        } else {
            differences.join("；")
        },
    );
    let gain = gain_comparison(&reference.gain, &converted.gain);
    // Each output channel must match the original channel it stands for.
    let matched: Vec<f64> = (0..converted.gain.plane.c)
        .map(|c| gain.correlation[source_channel(c, reference.gain.plane.c)][c])
        .collect();
    let centre_distance = ((gain.bright_reference[0] - gain.bright_output[0]).powi(2)
        + (gain.bright_reference[1] - gain.bright_output[1]).powi(2))
    .sqrt();
    push(
        "增益映射对齐",
        matched.iter().all(|v| *v >= 0.99)
            && !gain.swapped
            && gain.mean <= 0.05
            && gain.p999 <= 0.1
            && centre_distance <= 0.02,
        format!(
            "相关系数 {}，平均差 {:.4} stop，99.9% 分位 {:.4}，最大差 {:.4} stop{}，亮区中心 {:.3}/{:.3} → {:.3}/{:.3}；{} {}×{} → {}×{}（{}）",
            join_f64(&matched),
            gain.mean,
            gain.p999,
            gain.max,
            if gain.swapped { "，通道互换" } else { "" },
            gain.bright_reference[0],
            gain.bright_reference[1],
            gain.bright_output[0],
            gain.bright_output[1],
            reference.gain.matrix,
            reference.gain.plane.w,
            reference.gain.plane.h,
            converted.gain.plane.w,
            converted.gain.plane.h,
            converted.gain.matrix
        ),
    );
    for headroom in headrooms(&reference.gain.meta) {
        let stats = scene_stats(&reference, &converted, headroom);
        let weight_reference = weight(headroom, &reference.gain.meta);
        let weight_output = weight(headroom, &converted.gain.meta);
        let highlight_ok =
            stats.highlight_count == 0 || relative(stats.highlight.0, stats.highlight.1) <= 0.03;
        let shadow_ok = stats.shadow_count == 0 || relative(stats.shadow.0, stats.shadow.1) <= 0.03;
        let corners_ok = stats
            .corners
            .0
            .iter()
            .zip(&stats.corners.1)
            .all(|(a, b)| (a - b).abs() <= 0.1);
        push(
            &format!("HDR 重建，显示余量 {headroom:.2}×（权重 {:.2}/{:.2}）", weight_reference, weight_output),
            stats.p999 <= 0.1
                && stats.mean <= 0.03
                && stats.black_lift <= 1e-3
                && highlight_ok
                && shadow_ok
                && stats.colour_share <= 0.01
                && corners_ok,
            format!(
                "平均差 {:.4} stop，99.9% 分位 {:.4}，最大 {:.4}，黑位抬升 {:.5}；亮区 {:.4} → {:.4}，暗部 {:.4} → {:.4}，色彩占比差 {:.4}；四角增益 {} → {}",
                stats.mean,
                stats.p999,
                stats.max,
                stats.black_lift,
                stats.highlight.0,
                stats.highlight.1,
                stats.shadow.0,
                stats.shadow.1,
                stats.colour_share,
                join_f64(&stats.corners.0),
                join_f64(&stats.corners.1)
            ),
        );
    }
    // A declaration that leaves room for two readings makes the result depend
    // on the reader. Show what the other reading gives next to the verdict.
    if let Some(alternative) = alternative_reading(ff, output, &reference.gain, &converted.gain)? {
        let side = Side {
            base: converted.base.clone(),
            gain: alternative,
            chain: converted.chain.clone(),
            exif: converted.exif,
        };
        let difference = gain_comparison(&reference.gain, &side.gain);
        println!(
            "  info 另一种读法（{}）— 增益平均差 {:.4} stop，99.9% 分位 {:.4}，最大差 {:.4} stop",
            side.gain.matrix, difference.mean, difference.p999, difference.max
        );
        for headroom in headrooms(&reference.gain.meta) {
            let stats = scene_stats(&reference, &side, headroom);
            let passes = stats.p999 <= 0.1 && stats.mean <= 0.03 && stats.black_lift <= 1e-3;
            println!(
                "  info 另一种读法（{}），显示余量 {headroom:.2}× — 平均差 {:.4} stop，99.9% 分位 {:.4}，最大 {:.4}，黑位抬升 {:.5}",
                side.gain.matrix,
                stats.mean,
                stats.p999,
                stats.max,
                stats.black_lift
            );
            report.push((
                format!(
                    "参考 · 按“{}”读取，显示余量 {headroom:.2}×",
                    side.gain.matrix
                ),
                None,
                format!(
                    "平均差 {:.4} stop，99.9% 分位 {:.4}，最大 {:.4}，黑位抬升 {:.5}，{}",
                    stats.mean,
                    stats.p999,
                    stats.max,
                    stats.black_lift,
                    if passes {
                        "按此读法通过"
                    } else {
                        "按此读法仍有偏差"
                    }
                ),
            ));
        }
    }
    Ok(())
}

fn join(values: &[f32]) -> String {
    values
        .iter()
        .map(|v| format!("{v:.3}"))
        .collect::<Vec<_>>()
        .join("/")
}

fn join_f64(values: &[f64]) -> String {
    values
        .iter()
        .map(|v| format!("{v:.3}"))
        .collect::<Vec<_>>()
        .join("/")
}

#[test]
#[ignore = "needs XDREMUX_HDR_PIXEL_SAMPLES and FFmpeg"]
fn converted_files_reconstruct_the_same_hdr() {
    let samples: Vec<PathBuf> = match std::env::var("XDREMUX_HDR_PIXEL_SAMPLES_JSON") {
        Ok(paths) => serde_json::from_str(&paths).expect("expected a JSON array of HEIC paths"),
        Err(_) => {
            let paths = std::env::var_os("XDREMUX_HDR_PIXEL_SAMPLES")
                .expect("set XDREMUX_HDR_PIXEL_SAMPLES to the HEIC files to compare");
            std::env::split_paths(&paths)
                .filter(|path| !path.as_os_str().is_empty())
                .collect()
        }
    };
    assert!(!samples.is_empty(), "no HEIC samples supplied");
    let ff = Ffmpeg {
        exe: PathBuf::from(std::env::var("XDREMUX_FFMPEG").unwrap_or_else(|_| "ffmpeg".into())),
    };
    let version = String::from_utf8_lossy(
        &Command::new(&ff.exe)
            .arg("-version")
            .output()
            .expect("FFmpeg must be installed")
            .stdout,
    )
    .lines()
    .next()
    .unwrap_or("unknown")
    .to_owned();
    let work = std::env::temp_dir().join(format!("xdremux-hdr-pixels-{}", std::process::id()));
    std::fs::create_dir_all(&work).unwrap();
    let variants = std::env::var("XDREMUX_HDR_PIXEL_EXIF_VARIANTS")
        .map(|v| v != "0")
        .unwrap_or(true);
    let mut report = format!(
        "# HDR 成品像素级验证\n\n解码器：{version}。主图按 BT.709 有限范围转成 RGB 后以 sRGB 曲线线性化。重建公式为 `(base + offset_sdr) × 2^(w·G) − offset_hdr`，`w` 由显示余量的 log2 值在 `hdr_capacity_min` 与 `hdr_capacity_max` 之间插值，`G = gain_map_min + (gain_map_max − gain_map_min) × code^(1/gamma)`。比较在显示方向上进行。\n"
    );
    let mut failures: Vec<String> = Vec::new();
    let mut total = 0usize;
    for source in &samples {
        let name = source.file_name().unwrap().to_string_lossy().into_owned();
        let original = std::fs::read(source).expect("read the sample");
        let vendor =
            xdremux_core::container::extract_lhdr_from_bytes(&original).is_ok_and(|extracted| {
                extracted.gainmap_data.is_some() || extracted.mask_data.is_some()
            });
        let mut inputs: Vec<(String, Vec<u8>)> = vec![(name.clone(), original.clone())];
        if vendor && variants {
            for (label, orientation) in [
                ("Exif 2", 2u16),
                ("Exif 3", 3u16),
                ("Exif 4", 4u16),
                ("Exif 5", 5u16),
                ("Exif 6", 6u16),
                ("Exif 7", 7u16),
                ("Exif 8", 8u16),
            ] {
                let mut copy = original.clone();
                let meta = xdremux_core::isobmff::parse_source_meta(&copy).unwrap();
                match patch_exif(&mut copy, &meta, orientation) {
                    Ok(()) => inputs.push((format!("{name}，{label}"), copy)),
                    Err(error) => println!("  （跳过 {label} 副本：{error}）"),
                }
            }
        }
        let configs: &[(&str, &str)] = &[("Apple", APPLE), ("OPPO", OPPO)];
        for (input_name, input) in &inputs {
            for (mode, config) in configs {
                total += 1;
                let stem = format!(
                    "{}-{mode}",
                    input_name
                        .trim_end_matches(".HEIC")
                        .trim_end_matches(".heic")
                        .replace(['/', '，'], "_")
                );
                let input_path = work.join(format!("{stem}-in.heic"));
                let output = work.join(format!("{stem}.heic"));
                std::fs::write(&input_path, input).unwrap();
                println!("== {input_name} → {mode}");
                let mut checks = Vec::new();
                let outcome = convert(&input_path, &output, config).and_then(|()| {
                    std::fs::read(&output)
                        .map_err(|e| format!("read the output: {e}"))
                        .and_then(|bytes| {
                            let dump = std::env::var("XDREMUX_HDR_PIXEL_KEEP")
                                .is_ok()
                                .then_some((work.as_path(), stem.as_str()));
                            compare(&ff, input, &bytes, &mut checks, dump)
                        })
                });
                report.push_str(&format!(
                    "\n## {input_name} → {mode}\n\n| 检查 | 结果 | 数据 |\n|---|---|---|\n"
                ));
                match outcome {
                    Ok(()) => {
                        for (name, passed, detail) in &checks {
                            let verdict = match passed {
                                Some(true) => "通过",
                                Some(false) => "**未通过**",
                                // A reading the file leaves open; not part of
                                // the verdict.
                                None => "参考",
                            };
                            report.push_str(&format!("| {name} | {verdict} | {detail} |\n"));
                            if *passed == Some(false) {
                                failures.push(format!("{input_name} → {mode}：{name}"));
                            }
                        }
                    }
                    Err(error) => {
                        println!("  ERROR {error}");
                        report.push_str(&format!("| 整体 | **未通过** | 无法比较：{error} |\n"));
                        failures.push(format!("{input_name} → {mode}：{error}"));
                    }
                }
            }
        }
    }
    if std::env::var("XDREMUX_HDR_PIXEL_KEEP").is_err() {
        let _ = std::fs::remove_dir_all(&work);
    }
    if let Ok(path) = std::env::var("XDREMUX_HDR_PIXEL_REPORT") {
        std::fs::write(&path, &report).unwrap();
        println!("report written to {path}");
    }
    println!("\n{total} 组比较，{} 项未通过", failures.len());
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// The plane transforms are the reference the comparison leans on, so they are
/// checked against small patterns independently of any sample file.
#[test]
fn plane_transforms_match_their_definitions() {
    // 2 wide, 3 high: a b / c d / e f
    let source = Plane {
        w: 2,
        h: 3,
        c: 1,
        data: vec![1.0, 2.0, 3.0, 4.0, 5.0, 6.0],
    };
    let rows = |p: &Plane| -> Vec<Vec<f32>> {
        (0..p.h)
            .map(|y| (0..p.w).map(|x| p.at(x, y, 0)).collect())
            .collect()
    };
    assert_eq!(source.w, 2);
    assert_eq!(
        rows(&rotate_ccw(&source)),
        vec![vec![2.0, 4.0, 6.0], vec![1.0, 3.0, 5.0]]
    );
    assert_eq!(
        rows(&rotate_cw(&source)),
        vec![vec![5.0, 3.0, 1.0], vec![6.0, 4.0, 2.0]]
    );
    assert_eq!(
        rows(&transpose(&source)),
        vec![vec![1.0, 3.0, 5.0], vec![2.0, 4.0, 6.0]]
    );
    assert_eq!(
        rows(&transverse(&source)),
        vec![vec![6.0, 4.0, 2.0], vec![5.0, 3.0, 1.0]]
    );
    assert_eq!(
        rows(&flip_h(&source)),
        vec![vec![2.0, 1.0], vec![4.0, 3.0], vec![6.0, 5.0]]
    );
    assert_eq!(
        rows(&flip_v(&source)),
        vec![vec![5.0, 6.0], vec![3.0, 4.0], vec![1.0, 2.0]]
    );
    // A chain of two quarter turns and the Exif value for a half turn agree.
    assert_eq!(
        rows(&apply_chain(source.clone(), &vec![(0u8, 1u8), (0, 1)])),
        rows(&apply_exif(source.clone(), 3))
    );
    // Exchange left and right, then a quarter turn counter-clockwise: the
    // picture is transposed, which is EXIF 5.
    assert_eq!(
        rows(&apply_chain(source.clone(), &vec![(1u8, 1u8), (0, 1)])),
        rows(&transpose(&source))
    );
    // Exchange top and bottom, then the same quarter turn: EXIF 7.
    assert_eq!(
        rows(&apply_chain(source.clone(), &vec![(1u8, 0u8), (0, 1)])),
        rows(&transverse(&source))
    );
    // Each mirror chain alone states the plain mirrored orientations.
    assert_eq!(
        rows(&apply_chain(source.clone(), &vec![(1u8, 1u8), (0, 0)])),
        rows(&apply_exif(source.clone(), 2))
    );
    assert_eq!(
        rows(&apply_chain(source.clone(), &vec![(1u8, 0u8), (0, 0)])),
        rows(&apply_exif(source.clone(), 4))
    );
}

#[test]
fn parse_colr_nclx_reads_full_isobmff_box() {
    let bt601 = parse_colr_nclx(xdremux_core::isobmff::COLR_UNSPECIFIED_BT601_BOX).unwrap();
    assert_eq!(
        bt601,
        DeclaredColour {
            matrix: 6,
            full_range: true,
        }
    );
    assert_eq!(conversion_name(&bt601), Some("BT.601 full"));

    let srgb = parse_colr_nclx(xdremux_core::isobmff::COLR_SRGB_BOX).unwrap();
    assert_eq!(
        srgb,
        DeclaredColour {
            matrix: 2,
            full_range: true,
        }
    );
    assert_eq!(conversion_name(&srgb), Some("BT.601 full"));

    let pq = parse_colr_nclx(xdremux_core::isobmff::COLR_BT2020_PQ_BOX).unwrap();
    assert_eq!(
        pq,
        DeclaredColour {
            matrix: 9,
            full_range: true,
        }
    );
    assert_eq!(conversion_name(&pq), Some("BT.2020 full"));

    let limited_709: &[u8] = &[
        0x00, 0x00, 0x00, 0x13, b'c', b'o', b'l', b'r', b'n', b'c', b'l', b'x', 0x00, 0x01, 0x00,
        0x01, 0x00, 0x01, 0x00,
    ];
    let parsed_limited = parse_colr_nclx(limited_709).unwrap();
    assert_eq!(
        parsed_limited,
        DeclaredColour {
            matrix: 1,
            full_range: false,
        }
    );
    assert_eq!(conversion_name(&parsed_limited), Some("BT.709 limited"));

    // Non-nclx (e.g. prof/rICC) or truncated boxes return None.
    assert_eq!(parse_colr_nclx(&limited_709[..18]), None);
    let mut prof = limited_709.to_vec();
    prof[8..12].copy_from_slice(b"prof");
    assert_eq!(parse_colr_nclx(&prof), None);
}

#[test]
fn gain_matrices_preserve_channel_order_and_range() {
    // Eight-bit Y, Cb, Cr triplets for saturated primaries.
    for (matrix, full_range, codes, primary) in [
        (1, true, [54, 99, 255], 0),
        (6, false, [41, 240, 110], 2),
        (9, true, [67, 92, 255], 0),
    ] {
        let name = conversion_name(&DeclaredColour { matrix, full_range }).unwrap();
        let rgb = matrix_by_name(name)(&codes.map(|v| v as f32 / 255.0));
        for (channel, value) in rgb.into_iter().enumerate() {
            let expected = if channel == primary { 1.0 } else { 0.0 };
            assert!((value - expected).abs() < 0.01, "{name}: {rgb:?}");
        }
    }
}

#[test]
fn display_ratios_map_to_stops_and_signed_errors_count_equally() {
    let meta = xdremux_core::iso21496::build_iso_metadata(4.0);
    assert_eq!(headrooms(&meta), vec![1.0, 2.0, 4.0, 8.0]);
    assert_eq!(weight(1.0, &meta), 0.0);
    assert_eq!(weight(2.0, &meta), 0.5);
    assert_eq!(weight(4.0, &meta), 1.0);
    let side = |luma| Side {
        base: Plane {
            w: 2,
            h: 1,
            c: 3,
            data: vec![1.0; 6],
        },
        gain: Gain {
            plane: Plane {
                w: 2,
                h: 1,
                c: 1,
                data: vec![luma, 0.0],
            },
            meta: meta.clone(),
            matrix: "luma",
        },
        chain: Vec::new(),
        exif: 1,
    };
    for (a, b) in [(0.0, 1.0), (1.0, 0.0)] {
        let stats = scene_stats(&side(a), &side(b), 2.0);
        assert!((stats.mean - 0.5).abs() < 1e-5);
        assert!((stats.p999 - 1.0).abs() < 1e-5);
    }
}

#[test]
fn single_channel_gain_keeps_native_ffmpeg_codes() {
    let mut coded = Coded {
        chroma: 0,
        luma_depth: 10,
        length_size: 4,
        parameter_nals: vec![],
    };
    assert_eq!(pixel_format(&coded, false, false).unwrap(), "gray10le");
    coded.chroma = 1;
    assert_eq!(pixel_format(&coded, false, false).unwrap(), "yuv420p10le");
}
