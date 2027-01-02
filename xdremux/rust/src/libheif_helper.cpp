// channels == 0 requests an oriented SDR primary. Otherwise decode a
// specific coded item with its native precision and no display transforms.
#include <libheif/heif.h>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>

#if !LIBHEIF_HAVE_VERSION(1, 23, 4)
#error libheif-decoder requires libheif >= 1.23.4
#endif

extern "C" const char* xdremux_heif_runtime_version() noexcept { return heif_get_version(); }

namespace {
constexpr uint64_t max_pixels = 64ull * 1024 * 1024;
constexpr size_t max_input = 256ull * 1024 * 1024;
std::mutex decoder_mutex;
using Clock = std::chrono::steady_clock;
int cancelled(void* data) { return Clock::now() > *static_cast<Clock::time_point*>(data); }
void error_text(char* out, size_t len, const char* message) {
    if (out && len) std::snprintf(out, len, "%s", message ? message : "libheif error");
}
struct Init {
    heif_error status = heif_init(nullptr);
    ~Init() { if (status.code == heif_error_Ok) heif_deinit(); }
};
}

extern "C" int xdremux_heif_decoder_name(char* out, size_t len) noexcept {
    if (!out || !len) return 0;
    out[0] = 0;
    try {
        std::lock_guard<std::mutex> lock(decoder_mutex);
        Init init;
        if (init.status.code != heif_error_Ok) return 0;
        const heif_decoder_descriptor* descriptor = nullptr;
        if (heif_get_decoder_descriptors(heif_compression_HEVC, &descriptor, 1) < 1 || !descriptor) return 0;
        error_text(out, len, heif_decoder_descriptor_get_name(descriptor));
        return 1;
    } catch (...) { return 0; }
}

extern "C" int xdremux_heif_decode(const uint8_t* input, size_t input_len,
    uint32_t item_id, uint8_t channels, uint8_t* bit_depth,
    uint8_t** output, size_t* output_len, uint32_t* width, uint32_t* height,
    char* error, size_t error_len) noexcept {
    if (!output || !output_len || !width || !height) return 0;
    *output = nullptr; *output_len = 0; *width = 0; *height = 0;
    try {
        if (!input || !input_len || input_len > max_input) {
            error_text(error, error_len, "HEIF input exceeds native decode limit"); return 0;
        }
        const bool display = channels == 0;
        const bool mono = channels == 1;
        // Balance libheif initialization and cap concurrent native allocations.
        std::lock_guard<std::mutex> lock(decoder_mutex);
        Init init;
        if (init.status.code != heif_error_Ok) { error_text(error, error_len, init.status.message); return 0; }
        if (heif_get_version_number() < LIBHEIF_MAKE_VERSION(1, 23, 4)) {
            error_text(error, error_len, "libheif runtime version is too old"); return 0;
        }
        std::unique_ptr<heif_context, decltype(&heif_context_free)> ctx(heif_context_alloc(), heif_context_free);
        if (!ctx) { error_text(error, error_len, "cannot allocate libheif context"); return 0; }
        auto limits = heif_context_get_security_limits(ctx.get());
        limits->max_image_size_pixels = max_pixels;
        limits->max_memory_block_size = 256ull * 1024 * 1024;
        limits->max_total_memory = 512ull * 1024 * 1024;
        limits->max_number_of_tiles = 4096;
        auto status = heif_context_read_from_memory_without_copy(ctx.get(), input, input_len, nullptr);
        if (status.code != heif_error_Ok) { error_text(error, error_len, status.message); return 0; }
        heif_image_handle* raw_handle = nullptr;
        status = display ? heif_context_get_primary_image_handle(ctx.get(), &raw_handle)
                         : heif_context_get_image_handle(ctx.get(), item_id, &raw_handle);
        std::unique_ptr<heif_image_handle, decltype(&heif_image_handle_release)> handle(raw_handle, heif_image_handle_release);
        if (status.code != heif_error_Ok || !handle) { error_text(error, error_len, status.message); return 0; }

        heif_color_profile_nclx* raw_profile = nullptr;
        heif_image_handle_get_nclx_color_profile(handle.get(), &raw_profile);
        std::unique_ptr<heif_color_profile_nclx, decltype(&heif_nclx_color_profile_free)> profile(raw_profile, heif_nclx_color_profile_free);
        if (display && profile && (profile->transfer_characteristics == 16 || profile->transfer_characteristics == 18)) {
            error_text(error, error_len, "PQ/HLG HEIF needs HDR-aware decoding, not SDR fallback"); return 0;
        }
        std::unique_ptr<heif_decoding_options, decltype(&heif_decoding_options_free)> options(heif_decoding_options_alloc(), heif_decoding_options_free);
        if (!options) { error_text(error, error_len, "cannot allocate decoding options"); return 0; }
        auto deadline = Clock::now() + std::chrono::seconds(30);
        options->strict_decoding = 1;
        options->convert_hdr_to_8bit = display;
        options->ignore_transformations = !display;
        options->num_codec_threads = 4;
        options->cancel_decoding = cancelled;
        options->progress_user_data = &deadline;
        const auto channel = mono ? heif_channel_Y : heif_channel_interleaved;
        // A luma-only ISO layer can be stored in a 4:4:4 stream. Read Y
        // directly so no monochrome conversion or range expansion occurs.
        const bool rgb8 = display || heif_image_handle_get_luma_bits_per_pixel(handle.get()) == 8;
        const auto chroma = mono ? heif_chroma_undefined :
            (rgb8 ? heif_chroma_interleaved_RGB : heif_chroma_interleaved_RRGGBB_LE);
        heif_image* raw_image = nullptr;
        status = heif_decode_image(handle.get(), &raw_image, mono ? heif_colorspace_undefined : heif_colorspace_RGB, chroma, options.get());
        std::unique_ptr<heif_image, decltype(&heif_image_release)> image(raw_image, heif_image_release);
        if (status.code != heif_error_Ok || !image) { error_text(error, error_len, status.message); return 0; }
        int w = heif_image_get_width(image.get(), channel);
        int h = heif_image_get_height(image.get(), channel);
        if (w <= 0 || h <= 0 || uint64_t(w) * uint64_t(h) > max_pixels) {
            error_text(error, error_len, "invalid or oversized native HEIF raster"); return 0;
        }
        int stride = 0;
        const auto plane = heif_image_get_plane_readonly(image.get(), channel, &stride);
        const int bits = heif_image_get_bits_per_pixel_range(image.get(), channel);
        if (bits < 8 || bits > 16) {
            error_text(error, error_len, "invalid HEIF component precision"); return 0;
        }
        *bit_depth = uint8_t(bits);
        const size_t row = size_t(w) * (mono ? (bits > 8 ? 2 : 1) : rgb8 ? 3 : 6);
        if (!plane || stride <= 0 || size_t(stride) < row) {
            error_text(error, error_len, "invalid native HEIF pixel stride"); return 0;
        }
        size_t length = row * size_t(h);
        std::unique_ptr<uint8_t, decltype(&std::free)> packed(static_cast<uint8_t*>(std::malloc(length)), std::free);
        if (!packed) { error_text(error, error_len, "cannot allocate native HEIF pixels"); return 0; }
        for (int y = 0; y < h; ++y) std::memcpy(packed.get() + size_t(y) * row, plane + size_t(y) * size_t(stride), row);
        *output = packed.release(); *output_len = length; *width = uint32_t(w); *height = uint32_t(h);
        return 1;
    } catch (const std::exception& e) { error_text(error, error_len, e.what()); }
    catch (...) { error_text(error, error_len, "native HEIF decoder exception"); }
    return 0;
}

extern "C" void xdremux_heif_free_rgb(uint8_t* pixels) noexcept { std::free(pixels); }
