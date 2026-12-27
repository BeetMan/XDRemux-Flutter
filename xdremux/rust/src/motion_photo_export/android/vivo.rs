// SPDX-License-Identifier: GPL-3.0-only
//! vivo combined photo layout. Based on 21Z121Z1/XDRemux (634f1066),
//! xdremux-runtime/src/vivo_combined.rs and android_motion_photo.rs.
use super::super::strict_top_boxes;

const TYPE: &str = "motionphoto00010000000000000";
const END: &[u8] = b"\xff\xff\xff\xff\x1b\x2a\x39\x48\x57\x66\x75\x84\x93\xa2\xb3";

/// A camera original stores both extensions inside MP4 UUID boxes. A
/// combined export uses only an ExtInfo record between the still and MP4.
pub(super) fn camera_original(video: &[u8]) -> Result<bool, String> {
    let mut stream = false;
    let mut info = false;
    for b in strict_top_boxes(video, "vivo movie")? {
        if &b.kind != b"uuid" {
            continue;
        }
        let bytes = &video[b.payload_range()];
        stream |= bytes.starts_with(b"vivoMediaEStreamstreamdata");
        if let Some(tail) = bytes.strip_prefix(b"vivoMediaExtInfo") {
            info |= is_ext_info(tail);
        }
    }
    Ok(stream && info)
}

pub(super) fn is_ext_info(bytes: &[u8]) -> bool {
    let Some(body) = bytes
        .strip_prefix(b"vivo")
        .and_then(|v| v.strip_suffix(END))
        .and_then(|v| v.strip_suffix(TYPE.as_bytes()))
        .and_then(|v| v.strip_suffix(&47u32.to_be_bytes()))
        .and_then(|v| v.strip_suffix(b"cameralbum!"))
    else {
        return false;
    };
    let Some((json, length)) = body.split_last_chunk::<4>() else {
        return false;
    };
    json.len() == u32::from_be_bytes(*length) as usize
        && serde_json::from_slice::<serde_json::Value>(json).is_ok_and(|info| {
            info["com.android.camera.livephoto"] == TYPE
                && info["com.android.camera.imageTime"].is_u64()
        })
}

/// The gallery seeks by a frame number at 30 fps. Preserve the exact
/// timestamp in Android XMP, including an absent timestamp.
pub(super) fn cover_frame(timestamp_us: Option<i64>) -> Result<u32, String> {
    let frame = (i128::from(timestamp_us.unwrap_or(0)) * 30 + 500_000) / 1_000_000;
    if (frame * 1_000 + 15) / 30 > i128::from(i32::MAX) {
        return Err("vivo cover time exceeds the gallery's millisecond range".into());
    }
    Ok(frame as u32)
}

pub(super) fn ext_info(frame: u32) -> Vec<u8> {
    let json = format!(
        r#"{{"com.android.camera.imageTime":{frame},"com.android.camera.livephoto":"{TYPE}"}}"#
    );
    let mut bytes = b"vivo".to_vec();
    bytes.extend_from_slice(json.as_bytes());
    bytes.extend_from_slice(&(json.len() as u32).to_be_bytes());
    bytes.extend_from_slice(b"cameralbum!");
    bytes.extend_from_slice(&47u32.to_be_bytes());
    bytes.extend_from_slice(TYPE.as_bytes());
    bytes.extend_from_slice(END);
    bytes
}
