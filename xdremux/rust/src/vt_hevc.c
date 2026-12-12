/* VideoToolbox HEVC still-picture encoder for the Rust core (hevc/vt.rs).
 *
 * Public C API of VideoToolbox / CoreMedia / CoreVideo only: no private
 * symbols, no dlopen/dlsym. One session encodes a batch of same-format
 * pictures; every picture is a forced keyframe and is returned synchronously
 * as an Annex-B stream that starts with the session's VPS/SPS/PPS.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>


/* Keep in sync with `VtConfig` in hevc/vt.rs. */
typedef struct {
    int32_t width;
    int32_t height;
    int32_t monochrome;     /* 1: 4:0:0, 0: 4:2:0 */
    int32_t bit_depth;      /* 8 or 10 */
    int32_t full_range;     /* sample range of the pixel buffer */
    int32_t primaries;      /* 0 unspecified, 1 BT.709, 2 EBU 3213 (bt470bg), 9 BT.2020 */
    int32_t transfer;       /* 0 unspecified, 1 BT.709, 2 sRGB */
    int32_t matrix;         /* 0 unspecified, 1 BT.709, 2 BT.601, 9 BT.2020 */
    int32_t force_software; /* 1: never use the hardware encoder */
    float quality;          /* kVTCompressionPropertyKey_Quality, 0..1 */
} xdremux_vt_config;

/* Failure stages reported through `stage` (see vt.rs for the wording). */
enum {
    VT_STAGE_ARGUMENT = 1,
    VT_STAGE_CREATE = 2,
    VT_STAGE_PROFILE = 3,
    VT_STAGE_PROPERTY = 4,
    VT_STAGE_PREPARE = 5,
    VT_STAGE_PIXEL_BUFFER = 6,
    VT_STAGE_ENCODE = 7,
    VT_STAGE_OUTPUT = 8,
    VT_STAGE_DECODE = 9,
};

typedef struct {
    VTCompressionSessionRef session;
    xdremux_vt_config config;
    OSType pixel_format;
    int64_t frame_index;
    /* Written by the output callback, read after CompleteFrames returns. */
    CMSampleBufferRef sample;
    OSStatus sample_status;
} vt_session;

static void vt_output(void *refcon, void *frame_refcon, OSStatus status,
                      VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)frame_refcon;
    (void)flags;
    vt_session *s = (vt_session *)refcon;
    s->sample_status = status;
    if (status == noErr && sample != NULL) {
        if (s->sample != NULL) {
            CFRelease(s->sample);
        }
        s->sample = (CMSampleBufferRef)CFRetain(sample);
    }
}

static CFDictionaryRef vt_encoder_spec(int force_software, int allow_hardware) {
    /* Prefer the hardware encoder and let VideoToolbox fall back to the
     * software one; `force_software` (or a retry after a failed create)
     * turns hardware off. The key is public on macOS and, from 17.4, on iOS;
     * older iOS has no public way to choose and uses the system default. */
    CFBooleanRef enable = (force_software || !allow_hardware) ? kCFBooleanFalse : kCFBooleanTrue;
    if (__builtin_available(macOS 10.9, iOS 17.4, *)) {
        const void *keys[] = {kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder};
        const void *values[] = {enable};
        return CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                  &kCFTypeDictionaryValueCallBacks);
    }
    return NULL;
}

static OSStatus vt_set_number(VTCompressionSessionRef session, CFStringRef key, CFNumberType type,
                              const void *value) {
    CFNumberRef number = CFNumberCreate(NULL, type, value);
    OSStatus status = VTSessionSetProperty(session, key, number);
    CFRelease(number);
    return status;
}

void xdremux_vt_close(void *handle) {
    vt_session *s = (vt_session *)handle;
    if (s == NULL) {
        return;
    }
    if (s->session != NULL) {
        VTCompressionSessionInvalidate(s->session);
        CFRelease(s->session);
    }
    if (s->sample != NULL) {
        CFRelease(s->sample);
    }
    free(s);
}

/* Open a session. Returns NULL on failure with `*stage` / `*status` set.
 * `*using_hardware` reports the encoder VideoToolbox picked (-1 unknown). */
void *xdremux_vt_open(const xdremux_vt_config *config, int32_t *stage, int32_t *status,
                      int32_t *using_hardware) {
    *stage = 0;
    *status = 0;
    *using_hardware = -1;
    if (config == NULL || config->width <= 0 || config->height <= 0 ||
        (config->bit_depth != 8 && config->bit_depth != 10) ||
        (config->monochrome && config->bit_depth != 8)) {
        *stage = VT_STAGE_ARGUMENT;
        return NULL;
    }
    vt_session *s = (vt_session *)calloc(1, sizeof(vt_session));
    if (s == NULL) {
        *stage = VT_STAGE_ARGUMENT;
        return NULL;
    }
    s->config = *config;

    CFStringRef profile;
    if (config->monochrome) {
        profile = kVTProfileLevel_HEVC_Monochrome_AutoLevel;
        s->pixel_format = kCVPixelFormatType_OneComponent8;
    } else if (config->bit_depth == 10) {
        profile = kVTProfileLevel_HEVC_Main10_AutoLevel;
        s->pixel_format = config->full_range ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                                             : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
    } else {
        profile = kVTProfileLevel_HEVC_Main_AutoLevel;
        s->pixel_format = config->full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                             : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }

    OSStatus st = -1;
    for (int attempt = 0; attempt < 2 && s->session == NULL; attempt++) {
        /* Second attempt: hardware off, for hosts whose hardware encoder
         * refuses the session (virtual machines, exotic sizes). */
        if (attempt == 1 && config->force_software) {
            break;
        }
        CFDictionaryRef spec = vt_encoder_spec(config->force_software, attempt == 0);
        st = VTCompressionSessionCreate(NULL, config->width, config->height, kCMVideoCodecType_HEVC,
                                        spec, NULL, NULL, vt_output, s, &s->session);
        if (spec != NULL) {
            CFRelease(spec);
        }
        if (st != noErr) {
            s->session = NULL;
            continue;
        }
        st = VTSessionSetProperty(s->session, kVTCompressionPropertyKey_ProfileLevel, profile);
        if (st != noErr) {
            /* E.g. an encoder without this profile: drop it and retry. */
            VTCompressionSessionInvalidate(s->session);
            CFRelease(s->session);
            s->session = NULL;
            *stage = VT_STAGE_PROFILE;
        }
    }
    if (s->session == NULL) {
        if (*stage == 0) {
            *stage = VT_STAGE_CREATE;
        }
        *status = (int32_t)st;
        xdremux_vt_close(s);
        return NULL;
    }
    *stage = 0;

    VTSessionSetProperty(s->session, kVTCompressionPropertyKey_RealTime, kCFBooleanFalse);
    VTSessionSetProperty(s->session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    int32_t one = 1;
    st = vt_set_number(s->session, kVTCompressionPropertyKey_MaxKeyFrameInterval, kCFNumberSInt32Type, &one);
    if (st == noErr) {
        float quality = config->quality;
        st = vt_set_number(s->session, kVTCompressionPropertyKey_Quality, kCFNumberFloat32Type, &quality);
    }
    /* The VUI colour description comes from session properties; attachments
     * on the pixel buffer alone are not written to the stream. */
    if (st == noErr && config->primaries != 0) {
        CFStringRef primaries = kCVImageBufferColorPrimaries_ITU_R_709_2;
        if (config->primaries == 2) primaries = kCVImageBufferColorPrimaries_EBU_3213;
        if (config->primaries == 9) primaries = kCVImageBufferColorPrimaries_ITU_R_2020;
        st = VTSessionSetProperty(s->session, kVTCompressionPropertyKey_ColorPrimaries, primaries);
    }
    if (st == noErr && config->transfer != 0) {
        st = VTSessionSetProperty(s->session, kVTCompressionPropertyKey_TransferFunction,
                                  config->transfer == 2 ? kCVImageBufferTransferFunction_sRGB
                                                        : kCVImageBufferTransferFunction_ITU_R_709_2);
    }
    if (st == noErr && config->matrix != 0) {
        CFStringRef matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        if (config->matrix == 2) matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4;
        if (config->matrix == 9) matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020;
        st = VTSessionSetProperty(s->session, kVTCompressionPropertyKey_YCbCrMatrix, matrix);
    }
    if (st != noErr) {
        *stage = VT_STAGE_PROPERTY;
        *status = (int32_t)st;
        xdremux_vt_close(s);
        return NULL;
    }
    st = VTCompressionSessionPrepareToEncodeFrames(s->session);
    if (st != noErr) {
        *stage = VT_STAGE_PREPARE;
        *status = (int32_t)st;
        xdremux_vt_close(s);
        return NULL;
    }

    /* Readable on macOS and, from 17.4, on iOS; left at -1 elsewhere. */
    if (__builtin_available(macOS 10.9, iOS 17.4, *)) {
        CFTypeRef hardware = NULL;
        if (VTSessionCopyProperty(s->session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  NULL, &hardware) == noErr && hardware != NULL) {
            *using_hardware = CFBooleanGetValue((CFBooleanRef)hardware) ? 1 : 0;
            CFRelease(hardware);
        }
    }
    return s;
}

static void vt_copy_plane8(CVPixelBufferRef buffer, size_t plane, int planar, const uint8_t *src,
                           size_t width, size_t height) {
    uint8_t *dst = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane)
                          : CVPixelBufferGetBaseAddress(buffer);
    size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                           : CVPixelBufferGetBytesPerRow(buffer);
    for (size_t y = 0; y < height; y++) {
        memcpy(dst + y * stride, src + y * width, width);
    }
}

static CVPixelBufferRef vt_make_buffer(const vt_session *s, const void *p0, const void *p1,
                                       const void *p2) {
    const size_t width = (size_t)s->config.width, height = (size_t)s->config.height;
    const size_t cw = (width + 1) / 2, ch = (height + 1) / 2;
    const void *keys[] = {kCVPixelBufferIOSurfacePropertiesKey};
    CFDictionaryRef empty = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    const void *values[] = {empty};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferRef buffer = NULL;
    CVReturn cr = CVPixelBufferCreate(NULL, width, height, s->pixel_format, attrs, &buffer);
    CFRelease(attrs);
    CFRelease(empty);
    if (cr != kCVReturnSuccess || buffer == NULL) {
        return NULL;
    }
    CVPixelBufferLockBaseAddress(buffer, 0);
    if (s->config.monochrome) {
        vt_copy_plane8(buffer, 0, CVPixelBufferIsPlanar(buffer), (const uint8_t *)p0, width, height);
    } else if (s->config.bit_depth == 8) {
        vt_copy_plane8(buffer, 0, 1, (const uint8_t *)p0, width, height);
        const uint8_t *u = (const uint8_t *)p1, *v = (const uint8_t *)p2;
        uint8_t *dst = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
        for (size_t y = 0; y < ch; y++) {
            uint8_t *row = dst + y * stride;
            for (size_t x = 0; x < cw; x++) {
                row[2 * x] = u[y * cw + x];
                row[2 * x + 1] = v[y * cw + x];
            }
        }
    } else {
        /* 10 significant bits per sample, stored MSB-aligned in 16 bits. */
        const uint16_t *luma = (const uint16_t *)p0, *u = (const uint16_t *)p1,
                       *v = (const uint16_t *)p2;
        uint8_t *dst = CVPixelBufferGetBaseAddressOfPlane(buffer, 0);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0);
        for (size_t y = 0; y < height; y++) {
            uint16_t *row = (uint16_t *)(dst + y * stride);
            for (size_t x = 0; x < width; x++) {
                row[x] = (uint16_t)(luma[y * width + x] << 6);
            }
        }
        dst = CVPixelBufferGetBaseAddressOfPlane(buffer, 1);
        stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1);
        for (size_t y = 0; y < ch; y++) {
            uint16_t *row = (uint16_t *)(dst + y * stride);
            for (size_t x = 0; x < cw; x++) {
                row[2 * x] = (uint16_t)(u[y * cw + x] << 6);
                row[2 * x + 1] = (uint16_t)(v[y * cw + x] << 6);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static int vt_append(uint8_t **out, size_t *len, size_t *cap, const uint8_t *data, size_t size) {
    static const uint8_t start_code[4] = {0, 0, 0, 1};
    if (*len + size + 4 > *cap) {
        size_t grown = (*cap + size + 4) * 2;
        uint8_t *next = (uint8_t *)realloc(*out, grown);
        if (next == NULL) {
            return 0;
        }
        *out = next;
        *cap = grown;
    }
    memcpy(*out + *len, start_code, 4);
    memcpy(*out + *len + 4, data, size);
    *len += size + 4;
    return 1;
}

/* Encode one picture. Planes: monochrome uses p0 only (8-bit, width*height);
 * 4:2:0 8-bit takes Y, U, V as uint8 (chroma (w+1)/2 x (h+1)/2); 10-bit takes
 * the same three planes as uint16 holding 0..1023.
 * On success returns 0 and a malloc'd Annex-B stream (free with
 * xdremux_vt_free): VPS/SPS/PPS first (`*parameter_len` bytes including
 * start codes), then the picture's slice NALs. Non-VCL NALs in the sample
 * (SEI, AUD) are not copied. */
int32_t xdremux_vt_encode(void *handle, const void *p0, const void *p1, const void *p2,
                          uint8_t **out, size_t *out_len, size_t *parameter_len,
                          int32_t *status) {
    vt_session *s = (vt_session *)handle;
    *out = NULL;
    *out_len = 0;
    *parameter_len = 0;
    *status = 0;
    if (s == NULL || p0 == NULL || (!s->config.monochrome && (p1 == NULL || p2 == NULL))) {
        return VT_STAGE_ARGUMENT;
    }
    CVPixelBufferRef buffer = vt_make_buffer(s, p0, p1, p2);
    if (buffer == NULL) {
        return VT_STAGE_PIXEL_BUFFER;
    }
    if (s->sample != NULL) {
        CFRelease(s->sample);
        s->sample = NULL;
    }
    s->sample_status = -1;

    const void *keys[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
    const void *values[] = {kCFBooleanTrue};
    CFDictionaryRef frame_props = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
                                                     &kCFTypeDictionaryValueCallBacks);
    CMTime pts = CMTimeMake(s->frame_index++, 1);
    OSStatus st = VTCompressionSessionEncodeFrame(s->session, buffer, pts, CMTimeMake(1, 1), frame_props,
                                                  NULL, NULL);
    CFRelease(frame_props);
    CFRelease(buffer);
    if (st == noErr) {
        /* Blocks until the output callback has run for this frame. */
        st = VTCompressionSessionCompleteFrames(s->session, kCMTimeInvalid);
    }
    if (st == noErr) {
        st = s->sample_status;
    }
    if (st != noErr || s->sample == NULL) {
        *status = (int32_t)st;
        return VT_STAGE_ENCODE;
    }

    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(s->sample);
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(s->sample);
    if (format == NULL || block == NULL) {
        return VT_STAGE_OUTPUT;
    }
    uint8_t *stream = NULL;
    size_t len = 0, cap = 0;
    size_t set_count = 0;
    int nal_length_size = 4;
    st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, NULL, NULL, &set_count,
                                                            &nal_length_size);
    int ok = st == noErr && set_count > 0 && nal_length_size >= 1 && nal_length_size <= 4;
    for (size_t i = 0; ok && i < set_count; i++) {
        const uint8_t *set = NULL;
        size_t set_size = 0;
        st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &set, &set_size, NULL, NULL);
        ok = st == noErr && set != NULL && vt_append(&stream, &len, &cap, set, set_size);
    }
    const size_t params = len;

    size_t total = CMBlockBufferGetDataLength(block);
    uint8_t *data = ok && total > 0 ? (uint8_t *)malloc(total) : NULL;
    ok = ok && data != NULL && CMBlockBufferCopyDataBytes(block, 0, total, data) == kCMBlockBufferNoErr;
    size_t cursor = 0, pictures = 0;
    while (ok && cursor + (size_t)nal_length_size < total) {
        size_t nal_size = 0;
        for (int i = 0; i < nal_length_size; i++) {
            nal_size = (nal_size << 8) | data[cursor + (size_t)i];
        }
        cursor += (size_t)nal_length_size;
        if (nal_size == 0 || cursor + nal_size > total) {
            ok = 0;
            break;
        }
        int nal_type = (data[cursor] >> 1) & 0x3f;
        if (nal_type < 32) { /* VCL only */
            ok = vt_append(&stream, &len, &cap, data + cursor, nal_size);
            pictures++;
        }
        cursor += nal_size;
    }
    free(data);
    CFRelease(s->sample);
    s->sample = NULL;
    if (!ok || pictures == 0) {
        free(stream);
        *status = (int32_t)st;
        return VT_STAGE_OUTPUT;
    }
    *out = stream;
    *out_len = len;
    *parameter_len = params;
    return 0;
}

void xdremux_vt_free(uint8_t *stream) {
    free(stream);
}

/* ---- One-shot HEVC still-tile decode (gain maps, plan 0.5.0-C) ----
 *
 * The vendored software decoder (rust_h265) covers monochrome and 4:2:0;
 * 4:4:4 gain tiles (this writer's own Off-mode ISO output) decode through
 * VideoToolbox on Apple platforms. One call decodes one length-prefixed
 * still frame (parameter sets stripped) and copies the three planes of an
 * 8-bit 4:4:4 output buffer. Returns 1 on success; on failure returns 0
 * with `*status` holding a VT_STAGE_* code (2 create/format, 7 decode,
 * 8 output/copy) and `*out_format` the pixel format seen, if any. */

typedef struct {
    CVPixelBufferRef pixel_buffer;
    OSStatus decode_status;
} vt_decode_ctx;

/* No-op block-buffer free function: the frame memory stays owned by the
 * caller (see the VTDEC comment at the CMBlockBuffer call site). */
static void vt_no_free_block_memory(void *refcon, void *memory_block, size_t length) {
    (void)refcon;
    (void)memory_block;
    (void)length;
}

static void vt_decode_output(void *refcon, void *frame_refcon, OSStatus status,
                             VTDecodeFrameFlags flags, CVImageBufferRef image,
                             CMTime presentation_time_stamp, CMTime presentation_duration) {
    (void)frame_refcon;
    (void)flags;
    (void)presentation_time_stamp;
    (void)presentation_duration;
    vt_decode_ctx *ctx = (vt_decode_ctx *)refcon;
    ctx->decode_status = status;
    if (status == noErr && image != NULL) {
        if (ctx->pixel_buffer != NULL) {
            CFRelease(ctx->pixel_buffer);
        }
        ctx->pixel_buffer = (CVPixelBufferRef)CFRetain(image);
    }
}

int xdremux_vt_decode_hevc_tile(const uint8_t *vps, size_t vps_len, const uint8_t *sps,
                                size_t sps_len, const uint8_t *pps, size_t pps_len,
                                const uint8_t *frame, size_t frame_len,
                                uint8_t *out_y, size_t y_cap, uint8_t *out_u, size_t u_cap,
                                uint8_t *out_v, size_t v_cap, int32_t *out_w, int32_t *out_h,
                                int32_t *out_format, int32_t *status) {
    *status = VT_STAGE_ARGUMENT;
    *out_format = 0;
    if (vps == NULL || sps == NULL || pps == NULL || frame == NULL || out_y == NULL ||
        out_u == NULL || out_v == NULL || vps_len == 0 || sps_len == 0 || pps_len == 0 ||
        frame_len == 0) {
        return 0;
    }
    CMVideoFormatDescriptionRef format_desc = NULL;
    const uint8_t *arrays3[] = {vps, sps, pps};
    size_t lengths3[] = {vps_len, sps_len, pps_len};
    OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        NULL, 3, arrays3, lengths3, 4, NULL, &format_desc);
    if (st != noErr) {
        const uint8_t *arrays2[] = {sps, pps};
        size_t lengths2[] = {sps_len, pps_len};
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 2, arrays2, lengths2, 4,
                                                                 NULL, &format_desc);
    }
    if (st != noErr || format_desc == NULL) {
        *status = VT_STAGE_CREATE;
        return 0;
    }

    /* Request 4:4:4 8-bit output so chroma planes arrive at full size. */
    OSType wanted = 'x444';
    CFNumberRef wanted_num = CFNumberCreate(NULL, kCFNumberIntType, &wanted);
    const void *attr_keys[] = {kCVPixelBufferPixelFormatTypeKey};
    const void *attr_values[] = {wanted_num};
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, attr_keys, attr_values, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFRelease(wanted_num);

    vt_decode_ctx *ctx = (vt_decode_ctx *)calloc(1, sizeof(vt_decode_ctx));
    if (ctx == NULL) {
        *status = VT_STAGE_ARGUMENT;
        CFRelease(format_desc);
        return 0;
    }
    ctx->decode_status = noErr;
    VTDecompressionOutputCallbackRecord callback = {vt_decode_output, ctx};
    VTDecompressionSessionRef session = NULL;
    st = VTDecompressionSessionCreate(NULL, format_desc, NULL, attrs, &callback, &session);
    if (attrs != NULL) {
        CFRelease(attrs);
    }
    if (st != noErr || session == NULL) {
        CFRelease(format_desc);
        *status = VT_STAGE_CREATE;
        return 0;
    }

    CMBlockBufferRef block = NULL;
    /* The frame bytes stay caller-owned: pass a custom block source whose
     * FreeBlock is a no-op so CoreMedia never frees the caller's buffer
     * when the block buffer deallocates (it otherwise frees memoryBlock
     * itself — observed as a heap-use-after-free on the next decode). */
    CMBlockBufferCustomBlockSource block_source;
    block_source.version = kCMBlockBufferCustomBlockSourceVersion;
    block_source.AllocateBlock = NULL;
    block_source.FreeBlock = vt_no_free_block_memory;
    block_source.refCon = NULL;
    st = CMBlockBufferCreateWithMemoryBlock(NULL, (void *)frame, frame_len, NULL, &block_source,
                                            0, frame_len, 0, &block);
    CMSampleBufferRef sample = NULL;
    if (st == noErr) {
        size_t sample_size = frame_len;
        CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake(0, 1), kCMTimeInvalid};
        st = CMSampleBufferCreateReady(NULL, block, format_desc, 1, 1, &timing, 1, &sample_size,
                                       &sample);
    }
    if (st == noErr) {
        st = VTDecompressionSessionDecodeFrame(session, sample, 0, ctx, NULL);
    }
    if (st == noErr) {
        st = VTDecompressionSessionWaitForAsynchronousFrames(session);
    }
    int ok = (st == noErr && ctx->decode_status == noErr && ctx->pixel_buffer != NULL);
    if (ok) {
        CVPixelBufferRef pb = ctx->pixel_buffer;
        *out_format = (int32_t)CVPixelBufferGetPixelFormatType(pb);
        *out_w = (int32_t)CVPixelBufferGetWidth(pb);
        *out_h = (int32_t)CVPixelBufferGetHeight(pb);
        uint8_t *planes[3] = {out_y, out_u, out_v};
        size_t caps[3] = {y_cap, u_cap, v_cap};
        size_t plane_count = CVPixelBufferGetPlaneCount(pb);
        if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) == noErr) {
            if (plane_count == 3) {
                /* Planar 8-bit output: row-copy each plane. */
                for (int plane = 0; ok && plane < 3; plane++) {
                    size_t plane_w = CVPixelBufferGetWidthOfPlane(pb, plane);
                    size_t plane_h = CVPixelBufferGetHeightOfPlane(pb, plane);
                    size_t row_bytes = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
                    const uint8_t *src =
                        (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, plane);
                    if (src == NULL || plane_w * plane_h > caps[plane]) {
                        ok = 0;
                        break;
                    }
                    for (size_t row = 0; row < plane_h; row++) {
                        memcpy(planes[plane] + row * plane_w, src + row * row_bytes, plane_w);
                    }
                }
            } else if (plane_count == 2) {
                /* Semi-planar 16-bit output (observed for 'x444' here):
                 * plane 0 is u16 luma, plane 1 is u16 interleaved CbCr,
                 * samples left-justified for 8-bit streams (value << 8). */
                size_t w = (size_t)*out_w;
                size_t h = (size_t)*out_h;
                const uint16_t *src_y = (const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
                const uint16_t *src_c = (const uint16_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
                size_t row_y = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / sizeof(uint16_t);
                size_t row_c = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / sizeof(uint16_t);
                if (src_y == NULL || src_c == NULL || w * h > caps[0] || w * h > caps[1] ||
                    w * h > caps[2]) {
                    ok = 0;
                } else {
                    for (size_t row = 0; row < h; row++) {
                        for (size_t col = 0; col < w; col++) {
                            size_t at = row * w + col;
                            out_y[at] = (uint8_t)(src_y[row * row_y + col] >> 8);
                            out_u[at] = (uint8_t)(src_c[row * row_c + col * 2] >> 8);
                            out_v[at] = (uint8_t)(src_c[row * row_c + col * 2 + 1] >> 8);
                        }
                    }
                }
            } else {
                ok = 0;
            }
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        } else {
            ok = 0;
        }
        if (!ok) {
            *status = VT_STAGE_OUTPUT;
        }
    } else {
        *status = VT_STAGE_DECODE;
    }
    if (ctx->pixel_buffer != NULL) {
        CFRelease(ctx->pixel_buffer);
    }
    if (sample != NULL) {
        CFRelease(sample);
    }
    if (block != NULL) {
        CFRelease(block);
    }
    VTDecompressionSessionInvalidate(session);
    CFRelease(session);
    CFRelease(format_desc);
    free(ctx);
    return ok;
}
