// SPDX-License-Identifier: GPL-3.0-only
// Origin: XDRemux-upstream (09a907c9) Sources/XDTextureNative/include/xdremux_texture.h
#ifndef XDREMUX_TEXTURE_H
#define XDREMUX_TEXTURE_H

#include <stdint.h>

int xdremux_texture_prepare(const char *input, const char *directory, uint32_t max_dimension);
int xdremux_texture_infer(const char *input, const char *directory);
int xdremux_texture_statistics(
    const char *input,
    const char *output,
    const char *directory,
    uint32_t person_index,
    const char *effect,
    const char *tuning_json
);
int xdremux_texture_readback(const char *input, const char *output);
int xdremux_texture_encode_l8(const char *l8_path, uint32_t width, uint32_t height, const char *output_heic);

int xdremux_hdr_look_decode(const char *input, const char *directory);
int xdremux_hdr_look_anchor(const char *input, const char *directory, uint32_t width, uint32_t height);
int xdremux_hdr_look_video(const char *input, const char *directory, int unstyle);

#endif
