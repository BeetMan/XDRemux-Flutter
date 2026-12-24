use xdremux_core::iso21496::IsoMeta;

pub(super) fn gain_log2(code: f32, channel: usize, meta: &IsoMeta) -> f32 {
    let channel = if meta.channel_count == 1 { 0 } else { channel };
    let pick = |values: &[f32], fallback: f32| values.get(channel).copied().unwrap_or(fallback);
    let gamma = pick(&meta.gamma, 1.0);
    let gamma = if gamma > 0.0 { gamma } else { 1.0 };
    let min = pick(&meta.gain_map_min, 0.0);
    let max = pick(&meta.gain_map_max, 0.0);
    min + (max - min) * code.clamp(0.0, 1.0).powf(1.0 / gamma)
}

pub(super) fn weight(headroom: f32, meta: &IsoMeta) -> f32 {
    // IsoMeta stores both capacities in stops. Only the display ratio is linear.
    let low = meta.hdr_capacity_min;
    let high = meta.hdr_capacity_max;
    if (high - low).abs() < 1e-6 {
        return if headroom.log2() >= high { 1.0 } else { 0.0 };
    }
    ((headroom.log2() - low) / (high - low)).clamp(0.0, 1.0)
}

pub(super) fn scene(
    base_linear: f32,
    gain: f32,
    weight: f32,
    channel: usize,
    meta: &IsoMeta,
) -> f32 {
    if meta.base_rendition_is_hdr {
        return base_linear;
    }
    let channel = if meta.channel_count == 1 { 0 } else { channel };
    let pick = |values: &[f32], fallback: f32| values.get(channel).copied().unwrap_or(fallback);
    ((base_linear + pick(&meta.offset_sdr, 0.0)) * (weight * gain).exp2()
        - pick(&meta.offset_hdr, 0.0))
    .max(0.0)
}

pub(super) fn to_linear(value: f32) -> f32 {
    if value <= 0.04045 {
        value / 12.92
    } else {
        ((value + 0.055) / 1.055).powf(2.4)
    }
}
