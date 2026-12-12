//! VideoToolbox HEVC still-tile decode for 4:4:4 gain maps (Apple only).
//!
//! The vendored software decoder covers monochrome and 4:2:0; 4:4:4 gain
//! tiles (this writer's Off-mode ISO output) decode here through
//! `VTDecompressionSession` (`xdremux_vt_decode_hevc_tile` in
//! `src/vt_hevc.c`). Compiled whenever the target is macOS/iOS
//! (`cfg(xdremux_hevc_vt_decode)`), independent of the encode backend.

extern "C" {
    fn xdremux_vt_decode_hevc_tile(
        vps: *const u8,
        vps_len: usize,
        sps: *const u8,
        sps_len: usize,
        pps: *const u8,
        pps_len: usize,
        frame: *const u8,
        frame_len: usize,
        out_y: *mut u8,
        y_cap: usize,
        out_u: *mut u8,
        u_cap: usize,
        out_v: *mut u8,
        v_cap: usize,
        out_w: *mut i32,
        out_h: *mut i32,
        out_format: *mut i32,
        status: *mut i32,
    ) -> i32;
}

/// Decode one 8-bit 4:4:4 HEVC still tile (length-prefixed slices with
/// 4-byte lengths, parameter sets separate) to planar Y/U/V at the
/// tile's coded size. `expected_w × expected_h` sizes the buffers.
pub(crate) fn decode_hevc_444_tile(
    vps: &[u8],
    sps: &[u8],
    pps: &[u8],
    frame: &[u8],
    expected_w: u32,
    expected_h: u32,
    full_range: bool,
) -> Result<(Vec<u8>, Vec<u8>, Vec<u8>, u32, u32), String> {
    let cap = (expected_w as usize)
        .checked_mul(expected_h as usize)
        .ok_or("444 tile geometry overflow")?;
    let mut y = vec![0u8; cap];
    let mut u = vec![0u8; cap];
    let mut v = vec![0u8; cap];
    let (mut out_w, mut out_h, mut out_format, mut status) = (0i32, 0i32, 0i32, 0i32);
    let ok = unsafe {
        xdremux_vt_decode_hevc_tile(
            vps.as_ptr(),
            vps.len(),
            sps.as_ptr(),
            sps.len(),
            pps.as_ptr(),
            pps.len(),
            frame.as_ptr(),
            frame.len(),
            y.as_mut_ptr(),
            y.len(),
            u.as_mut_ptr(),
            u.len(),
            v.as_mut_ptr(),
            v.len(),
            &mut out_w,
            &mut out_h,
            &mut out_format,
            &mut status,
        )
    };
    if ok != 1 {
        return Err(format!("VideoToolbox 444 decode failed at stage {status}"));
    }
    // 'x444' == 0x78343434
    if out_format != 0x7834_3434 {
        return Err(format!(
            "VideoToolbox returned pixel format {out_format:#010x}, expected x444"
        ));
    }
    if out_w <= 0 || out_h <= 0 {
        return Err("VideoToolbox returned empty geometry".into());
    }
    // The 'x444' output surface carries limited-range samples even when
    // the coded stream is full-range (verified against libyuv/ffmpeg
    // decodes of the same tiles: Y maps by round(c*219/255)+16, chroma
    // center-anchored). Undo that conversion when the SPS signalled
    // full range so callers see the coded sample values.
    if full_range {
        for sample in &mut y {
            *sample =
                (((f32::from(*sample) - 16.0) * (255.0 / 219.0)).round()).clamp(0.0, 255.0) as u8;
        }
        for plane in [&mut u, &mut v] {
            for sample in plane.iter_mut() {
                let converted = ((f32::from(*sample) - 128.0) * (255.0f32 / 219.0)).round() + 128.0;
                *sample = converted.clamp(0.0, 255.0) as u8;
            }
        }
    }
    Ok((y, u, v, out_w as u32, out_h as u32))
}
