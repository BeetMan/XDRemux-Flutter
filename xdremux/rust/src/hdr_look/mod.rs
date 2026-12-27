// SPDX-License-Identifier: GPL-3.0-only
//! HDR Look for static HEIC and paired Apple Live Photos. A plan only inspects
//! the source graph. Rendering uses the camera's embedded resources at full
//! coded resolution, independent of preview.
mod deltm;
mod movie;
mod resources;

use crate::apple_texture::{self, WorkDir};
use crate::iso_validate;
use crate::isobmff::{self, ParsedMeta};
use crate::live_photo_publish::{compare_file, parent_of, Publication};
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
};

type Result<T> = std::result::Result<T, String>;

fn io(error: std::io::Error) -> String {
    format!("HDR Look: {error}")
}

fn adapter() -> Result<PathBuf> {
    if !apple_texture::native_texture_os_supported() {
        return Err("Live Photo HLG, De-LTM and legacy Apple gain map readback require Apple Silicon, macOS 27+ and the Apple adapter".into());
    }
    apple_texture::discover_and_probe_adapter()
}

fn adapter_request(adapter: &Path, operation: &str, input: &Path, dir: &Path) -> Result<Value> {
    apple_texture::run_adapter_request(
        adapter,
        &json!({
            "schema_version": apple_texture::TEXTURE_ADAPTER_SCHEMA_VERSION,
            "operation": operation,
            "input_path": input,
            "output_path": dir,
        }),
        operation,
    )
}

fn readback(
    adapter: &Path,
    bytes: &[u8],
    dir: &Path,
    expected: (u32, u32),
    legacy: bool,
) -> Result<f64> {
    let file = dir.join("hdr.heic");
    fs::write(&file, bytes).map_err(io)?;
    let op = if legacy {
        "hdr-look-readback-apple"
    } else {
        "hdr-look-readback"
    };
    let facts = adapter_request(adapter, op, &file, dir)?;
    let (w, h) = (facts["width"].as_u64(), facts["height"].as_u64());
    let size = (Some(u64::from(expected.0)), Some(u64::from(expected.1)));
    if (w, h) != size && (h, w) != size {
        return Err(format!(
            "ImageIO gain geometry disagrees with encoded {expected:?}"
        ));
    }
    facts["headroom"]
        .as_f64()
        .filter(|&v| v > 1.)
        .ok_or_else(|| "no HDR headroom".to_string())
}

fn render(
    source: &[u8],
    meta: &ParsedMeta,
    styles: &resources::Styles,
    size: (u32, u32),
) -> Result<(Vec<u8>, Value)> {
    let adapter = adapter()?;
    let work = WorkDir::new("hdr_look")?;
    let dir = work.path();
    let input = dir.join("source.heic");
    fs::write(&input, source).map_err(io)?;
    fs::write(dir.join("styles.plist"), &styles.metadata).map_err(io)?;
    fs::write(dir.join("linear.heic"), &styles.linear).map_err(io)?;
    fs::write(dir.join("delta.heic"), &styles.delta).map_err(io)?;
    let observations = adapter_request(&adapter, "hdr-look-decode", &input, dir)?;
    let dims = |(w, h): (u32, u32)| (w as usize, h as usize);
    let map = deltm::render(dir, dims(size), dims(styles.thumbnail_size), observations)?;
    let iso = crate::iso21496::IsoMeta {
        gain_map_min: map.min_ev.map(|v| v as f32).to_vec(),
        gain_map_max: map.max_ev.map(|v| v as f32).to_vec(),
        gamma: map.gamma.map(|v| v as f32).to_vec(),
        offset_sdr: vec![map.offset as f32; 3],
        offset_hdr: vec![map.offset as f32; 3],
        hdr_capacity_min: 0.,
        hdr_capacity_max: map.capacity_ev as f32,
        base_rendition_is_hdr: false,
        scale: map.capacity_ev.exp2() as f32,
        channel_count: 3,
        use_base_color_space: true,
    };
    let output =
        crate::isobmff_write::assemble_hdr_look(source, &map.pixels, map.width, map.height, &iso)?;
    let gain = iso_validate::validate_gain_map_structure(&output)?;
    let after = isobmff::parse_source_meta(&output)?;
    let (written, _) = crate::jpeg_export_heif::iso_gain_metadata(
        &output,
        &after,
        gain.tmap_item_id,
        gain.gain_map_item_id,
    )?;
    if gain.channel_count != 3
        || written.channel_count != 3
        || (gain.width, gain.height) != (map.width, map.height)
    {
        return Err("De-LTM requires an ISO RGB gain map at the rendered resolution".into());
    }
    resources::verify_primary(source, meta, &output, &after)?;
    let headroom = readback(&adapter, &output, dir, (gain.width, gain.height), false)?;
    Ok((
        output,
        json!({
            "format": "iso", "channels": 3, "width": gain.width,
            "height": gain.height, "headroom": headroom,
        }),
    ))
}

fn preserved_gain(source: &[u8], meta: &ParsedMeta, dry_run: bool) -> Result<Value> {
    if meta.items.iter().any(|i| i.itype == "tmap") {
        let gain = iso_validate::validate_gain_map_graph(source)?;
        let (iso, _) = crate::jpeg_export_heif::iso_gain_metadata(
            source,
            meta,
            gain.tmap_item_id,
            gain.gain_map_item_id,
        )?;
        if dry_run {
            crate::linear_thumbnail::iso_gain_map_probe(source, meta)?;
        } else {
            let decoded = crate::linear_thumbnail::decode_iso_gain_map(source, meta)?;
            if (decoded.width, decoded.height) != (gain.width, gain.height) {
                return Err("decoded ISO gain dimensions disagree with grid".into());
            }
        }
        return Ok(json!({
            "format": "iso", "channels": gain.channel_count, "width": gain.width,
            "height": gain.height, "headroom": iso.hdr_capacity_max.exp2(),
        }));
    }
    let id = resources::auxiliary(meta, resources::APPLE_GAIN_URI, "Apple HDR gain map")
        .map_err(|e| format!("source has no valid ISO or Apple HDR gain map: {e}"))?;
    let size = resources::dimensions(meta, id)?;
    let mut facts = json!({"format": "apple", "width": size.0, "height": size.1});
    if !dry_run {
        let work = WorkDir::new("hdr_legacy")?;
        facts["headroom"] = json!(readback(&adapter()?, source, work.path(), size, true)?);
    }
    Ok(facts)
}

struct SourceMovie {
    bytes: Vec<u8>,
    primary: movie::LiveHdrPrimary,
    still_time_us: i64,
}

impl SourceMovie {
    fn read(still: &[u8], path: &Path) -> Result<Self> {
        let bytes = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
        crate::motion_photo_export::verify_apple_pair(still, &bytes)?;
        let primary = movie::live_hdr_primary(&bytes)?;
        let still_time_us = crate::motion_photo_export::apple_still_image_time_us(&bytes)?
            .ok_or("Missing Apple still-image-time in Live Photo MOV")?;
        crate::live_photo_styles::require_hdr_look_tracks(&bytes)?;
        Ok(Self {
            bytes,
            primary,
            still_time_us,
        })
    }
}

fn require_new(path: &Path) -> Result<()> {
    if path.try_exists().map_err(io)? {
        return Err(format!(
            "refusing to replace existing file: {}",
            path.display()
        ));
    }
    Ok(())
}

pub(crate) fn process(
    input: &Path,
    video: Option<&Path>,
    output: &Path,
    de_ltm: bool,
    hdr_upconvert: bool,
    dry_run: bool,
) -> Result<Value> {
    if !de_ltm && !hdr_upconvert {
        return Err("enable De-LTM or HDR upconversion".into());
    }
    crate::progress::check_cancelled()?;
    let bundle = video.is_some()
        && output
            .extension()
            .is_some_and(|v| v.eq_ignore_ascii_case("pvt"));
    if !bundle
        && !output
            .extension()
            .is_some_and(|v| v.eq_ignore_ascii_case("heic"))
    {
        return Err("HDR Look output must end in .heic or, for a Live Photo, .pvt".into());
    }
    require_new(output)?;
    let still_path = if bundle {
        output.join(
            output
                .with_extension("heic")
                .file_name()
                .ok_or("missing PVT name")?,
        )
    } else {
        output.to_path_buf()
    };
    let movie_path = still_path.with_extension("mov");
    if video.is_some() && !bundle {
        require_new(&movie_path)?;
    }

    let source = fs::read(input).map_err(|e| format!("read {}: {e}", input.display()))?;
    let meta = isobmff::parse_source_meta(&source)
        .map_err(|e| format!("expected a HEIC still image: {e}"))?;
    let size = resources::dimensions(&meta, meta.primary_id)?;
    let mut report = json!({
        "success": true, "status": if dry_run { "planned" } else { "success" },
        "input": input, "output": output, "width": size.0, "height": size.1,
        "mode": if de_ltm { "de-ltm" } else { "preserve-gain-map" },
    });
    let motion = if let Some(path) = video {
        let motion = SourceMovie::read(&source, path)?;
        report["input_video"] = json!(path);
        report["output_still"] = json!(still_path);
        report["output_video"] = json!(movie_path);
        report["motion_format"] = json!(if bundle { "pvt" } else { "pair" });
        if bundle {
            report["output_metadata"] = json!(output.join(crate::live_photo_bundle::METADATA_FILE));
        }
        report["video"] = json!({
            "width": motion.primary.width, "height": motion.primary.height,
            "frames": motion.primary.presentation_ticks.len(), "still_time_us": motion.still_time_us,
            "codec": "hevc-main10", "color_primaries": "bt2020", "transfer": "hlg"
        });
        Some(motion)
    } else {
        None
    };
    let (bytes, styles) = if de_ltm {
        let styles = resources::extract(&source, &meta)?;
        report["styles_version"] = json!(styles.version);
        if dry_run {
            report["gain_map"] = json!({"format": "iso", "channels": 3});
            return Ok(report);
        }
        let (bytes, gain) = render(&source, &meta, &styles, size)?;
        report["gain_map"] = gain;
        (bytes, Some(styles))
    } else {
        report["gain_map"] = preserved_gain(&source, &meta, dry_run)?;
        if dry_run {
            return Ok(report);
        }
        // Without a long gap in the motion thumbnails, video exposure
        // metadata is sufficient even for a still without Styles resources.
        let styles = motion
            .as_ref()
            .and_then(|_| resources::extract(&source, &meta).ok());
        (source, styles)
    };
    crate::progress::check_cancelled()?;
    if let Some(motion) = motion {
        let (mov, facts) = deltm::render_live(&motion, &bytes, styles.as_ref(), de_ltm)?;
        if crate::motion_photo_export::apple_still_image_time_us(&mov)?
            != Some(motion.still_time_us)
        {
            return Err("HLG output lost the original still-image-time".into());
        }
        crate::progress::check_cancelled()?;
        if bundle {
            crate::live_photo_bundle::publish_new_heic_bundle(&bytes, &mov, output)?;
        } else {
            fs::create_dir_all(parent_of(output)).map_err(io)?;
            crate::live_photo::publish_pair(&bytes, &mov, output, &movie_path, false)?;
        }
        report["video"] = facts;
        report["video_bytes"] = json!(mov.len());
    } else {
        fs::create_dir_all(parent_of(output)).map_err(io)?;
        let mut publication = Publication::new(false);
        publication.stage_file(output, &bytes)?;
        publication.finish("HDR Look", || compare_file(output, &bytes))?;
    }
    report["bytes"] = json!(bytes.len());
    Ok(report)
}
