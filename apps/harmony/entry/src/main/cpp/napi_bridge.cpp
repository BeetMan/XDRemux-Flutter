#include "napi/native_api.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <cmath>
#include <exception>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <string>

#include "ps3_pipeline.h"
#include "transfer_bridge.h"
#include "moving_photo_remux.h"

// Keep this declaration byte-for-byte compatible with xdremux/rust/src/lib.rs.
// The Rust result owns all six string pointers until the by-value free function
// is called. Do not change this to a pointer-to-struct ABI.
extern "C" {
struct XdremuxClassificationResult {
    char *mode_key;
    char *folder_name;
    char *status;
    char *raw_user_comment;
    bool has_tag_flags;
    std::uint64_t tag_flags;
    std::uint64_t unknown_flags;
    char *hdr_kind;
    char *family;
};

struct XdremuxConversionResult {
    bool success;
    char *mode;
    char *family;
    double edr_scale;
    double gain_map_max;
    char *error_message;
};

struct XdremuxConvertConfig {
    std::uint8_t oppo_compat;
    std::uint8_t oppo_camera_tail;
    std::uint8_t strict_tmap;
    std::uint8_t apple_photographic_styles;
    std::uint8_t apple_portrait;
};

char *xdremux_version();
void xdremux_free_string(char *value);
XdremuxClassificationResult xdremux_classify(const char *input_path);
void xdremux_free_classification_result(XdremuxClassificationResult result);
char *xdremux_inspect_photo_details(const char *input_path);
char *xdremux_huawei_inspect(const char *input_path);
char *xdremux_diagnose_portrait(const char *input_path);
char *xdremux_remux_huawei_portrait(const char *input_path, const char *output_path);
bool xdremux_verify_huawei_portrait_output(const char *path);
char *xdremux_attach_style_layers(
    const char *input_path,
    const char *output_path,
    std::uint64_t grain_seed,
    std::uint32_t flags);
char *xdremux_motion_photo_inspect(const char *input_path);
char *xdremux_motion_photo_split(const char *input_path, const char *output_directory);
char *xdremux_motion_photo_extract_still(const char *input_path, const char *output_path);
char *xdremux_make_live_photo(const char *source_path, const char *still_path, const char *out_dir);
std::uint8_t xdremux_live_photo_pair_valid(const char *still_path, const char *mov_path);
char *xdremux_make_live_photo_bundle(const char *still_path, const char *mov_path, const char *bundle_path);
XdremuxConversionResult xdremux_convert_with_progress(
    const char *input_path,
    const char *output_path,
    const XdremuxConvertConfig *config,
    std::uint32_t handle);
std::uint32_t xdremux_progress_begin();
void xdremux_progress_end(std::uint32_t handle);
void xdremux_read_progress_for(std::uint32_t handle, std::uint32_t *buf);
void xdremux_free_result(XdremuxConversionResult result);
std::uint8_t xdremux_inject_texture_styles(
    const char *input_path,
    const char *output_path,
    std::uint64_t grain_seed);
std::uint8_t xdremux_inject_semantic_mattes(
    const char *input_path,
    const char *output_path);
bool xdremux_verify_styles_output(const char *path);
bool xdremux_verify_styles3_output(const char *path);
bool xdremux_verify_portrait_output(const char *path);
bool xdremux_verify_output(const char *path);
bool xdremux_verify_hdr_jpeg_output(const char *path);
bool xdremux_verify_google_motion_photo_output(const char *path, const char *target);
char *xdremux_plan_output(const char *input_path, const char *config_json);
char *xdremux_convert_pipeline(
    const char *input_path,
    const char *output_path,
    const char *config_json,
    std::uint32_t handle);
void xdremux_progress_cancel(std::uint32_t handle);
char *xdremux_discover_apple_live_movie(const char *still_path);
char *xdremux_verify_apple_live_pair(const char *still_path, const char *movie_path);
char *xdremux_export_google_motion_photo_with_quality(
    const char *still_path,
    const char *movie_path,
    const char *output_path,
    const char *target,
    std::uint8_t jpeg_quality);
char *xdremux_pair_apple_live_movie(
    const char *still_path,
    const char *source_movie_path,
    std::uint8_t bundle);
std::uint8_t xdremux_live_photo_bundle_valid(const char *bundle_path);
}

static_assert(sizeof(bool) == 1, "Rust bool ABI must be one byte on OHOS");
static_assert(offsetof(XdremuxClassificationResult, mode_key) == 0);
static_assert(offsetof(XdremuxClassificationResult, folder_name) == 8);
static_assert(offsetof(XdremuxClassificationResult, status) == 16);
static_assert(offsetof(XdremuxClassificationResult, raw_user_comment) == 24);
static_assert(offsetof(XdremuxClassificationResult, has_tag_flags) == 32);
static_assert(offsetof(XdremuxClassificationResult, tag_flags) == 40);
static_assert(offsetof(XdremuxClassificationResult, unknown_flags) == 48);
static_assert(offsetof(XdremuxClassificationResult, hdr_kind) == 56);
static_assert(offsetof(XdremuxClassificationResult, family) == 64);
static_assert(sizeof(XdremuxClassificationResult) == 72);
static_assert(offsetof(XdremuxConversionResult, success) == 0);
static_assert(offsetof(XdremuxConversionResult, mode) == 8);
static_assert(offsetof(XdremuxConversionResult, family) == 16);
static_assert(offsetof(XdremuxConversionResult, edr_scale) == 24);
static_assert(offsetof(XdremuxConversionResult, gain_map_max) == 32);
static_assert(offsetof(XdremuxConversionResult, error_message) == 40);
static_assert(sizeof(XdremuxConversionResult) == 48);
static_assert(sizeof(XdremuxConvertConfig) == 5);

namespace {

std::mutex g_core_mutex;

struct RustStringDeleter {
    void operator()(char *value) const noexcept
    {
        if (value != nullptr) {
            xdremux_free_string(value);
        }
    }
};

struct ClassificationResultGuard {
    XdremuxClassificationResult value{};
    bool owns_result = false;

    ~ClassificationResultGuard()
    {
        if (owns_result) {
            xdremux_free_classification_result(value);
        }
    }
};

struct ConversionResultGuard {
    XdremuxConversionResult value{};
    bool owns_result = false;

    ~ConversionResultGuard()
    {
        if (owns_result) {
            xdremux_free_result(value);
        }
    }
};

struct ClassificationCopy {
    std::optional<std::string> mode_key;
    std::optional<std::string> folder_name;
    std::optional<std::string> status;
    std::optional<std::string> raw_user_comment;
    bool has_tag_flags = false;
    std::uint64_t tag_flags = 0;
    std::uint64_t unknown_flags = 0;
    std::optional<std::string> hdr_kind;
    std::optional<std::string> family;
};

struct ConversionCopy {
    bool success = false;
    std::optional<std::string> mode;
    std::optional<std::string> family;
    double edr_scale = 0.0;
    double gain_map_max = 0.0;
    std::optional<std::string> error_message;
};

// Photographic Styles 3 is intentionally outside Rust's five-byte
// ConvertConfig ABI. It travels through the N-API options object and is
// consumed by the bridge while the same core mutex is held as conversion.
struct Ps3Options {
    bool enabled = false;
    std::uint64_t grain_seed = 0;
};

struct AsyncContext {
    enum class Operation {
        VERSION,
        CLASSIFY,
        INSPECT,
        HUAWEI_INSPECT,
        DIAGNOSE_PORTRAIT,
        REMUX_HUAWEI_PORTRAIT,
        ATTACH_STYLE_LAYERS,
        VERIFY_HUAWEI_PORTRAIT,
        MOTION_INSPECT,
        MOTION_SPLIT,
        MOTION_EXTRACT_STILL,
        LIVE_PHOTO_MAKE,
        LIVE_PHOTO_PAIR_VALID,
        LIVE_PHOTO_BUNDLE_MAKE,
        LIVE_PHOTO_BUNDLE_VALID,
        MOVING_VIDEO,
        PLAN_OUTPUT,
        CONVERT_PIPELINE,
        VERIFY_OUTPUT,
        VERIFY_HDR_JPEG_OUTPUT,
        VERIFY_STYLES3_OUTPUT,
        VERIFY_PORTRAIT_OUTPUT,
        DISCOVER_APPLE_LIVE_MOVIE,
        VERIFY_APPLE_LIVE_PAIR,
        EXPORT_GOOGLE_MOTION_PHOTO,
        VERIFY_GOOGLE_MOTION_PHOTO_OUTPUT,
        PAIR_APPLE_LIVE_MOVIE,
        CONVERT,
    };

    napi_async_work async_work = nullptr;
    napi_deferred deferred = nullptr;
    Operation operation = Operation::VERSION;
    std::string input_path;
    std::string output_path;
    std::string still_path;
    std::string movie_path;
    std::string config_json;
    std::string target;
    std::string version;
    std::string details_json;
    std::string huawei_json;
    std::string portrait_json;
    std::string style_layers_json;
    std::string motion_json;
    std::string motion_split_json;
    std::string live_photo_json;
    MovingPhotoVideoProbe video;
    std::string json_result;
    ClassificationCopy classification;
    ConversionCopy conversion;
    XdremuxConvertConfig config{};
    Ps3Options ps3;
    std::uint32_t progress_handle = 0;
    bool live_photo_pair_valid = false;
    bool huawei_portrait_valid = false;
    bool bool_result = false;
    std::uint8_t jpeg_quality = 95;
    std::uint8_t bundle_flag = 0;
    std::uint64_t grain_seed = 0;
    std::uint32_t style_layer_flags = 0;
    bool failed = false;
    std::array<char, 512> error_message{};
};

void set_error(AsyncContext &context, const char *message) noexcept
{
    context.failed = true;
    const char *source = message == nullptr ? "native xdremux operation failed" : message;
    const size_t capacity = context.error_message.size() - 1;
    const size_t length = std::min(std::strlen(source), capacity);
    std::memcpy(context.error_message.data(), source, length);
    context.error_message[length] = '\0';
}

std::optional<std::string> copy_optional_string(const char *value)
{
    if (value == nullptr) {
        return std::nullopt;
    }
    return std::string(value);
}

bool read_string(napi_env env, napi_value value, std::string &output)
{
    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
        return false;
    }
    std::string buffer(length + 1, '\0');
    if (napi_get_value_string_utf8(env, value, buffer.data(), buffer.size(), &length) != napi_ok) {
        return false;
    }
    output.assign(buffer.data(), length);
    return true;
}

void execute_operation(napi_env, void *data)
{
    auto *context = static_cast<AsyncContext *>(data);
    try {
        // Keep the Rust call off the UI thread and serialize it for P1.
        // Progress polling does not use this mutex.
        std::lock_guard<std::mutex> lock(g_core_mutex);
        switch (context->operation) {
        case AsyncContext::Operation::VERSION: {
            std::unique_ptr<char, RustStringDeleter> value(xdremux_version());
            if (!value) {
                set_error(*context, "xdremux_version returned a null string");
                return;
            }
            context->version.assign(value.get());
            return;
        }
        case AsyncContext::Operation::INSPECT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_inspect_photo_details(context->input_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_inspect_photo_details returned a null report");
                return;
            }
            context->details_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::HUAWEI_INSPECT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_huawei_inspect(context->input_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_huawei_inspect returned a null report");
                return;
            }
            context->huawei_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::DIAGNOSE_PORTRAIT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_diagnose_portrait(context->input_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_diagnose_portrait returned a null report");
                return;
            }
            context->portrait_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::REMUX_HUAWEI_PORTRAIT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_remux_huawei_portrait(
                    context->input_path.c_str(), context->output_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_remux_huawei_portrait returned a null report");
                return;
            }
            context->huawei_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::ATTACH_STYLE_LAYERS: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_attach_style_layers(
                    context->input_path.c_str(),
                    context->output_path.c_str(),
                    context->grain_seed,
                    context->style_layer_flags));
            if (!value) {
                set_error(*context, "xdremux_attach_style_layers returned a null report");
                return;
            }
            context->style_layers_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::VERIFY_HUAWEI_PORTRAIT: {
            context->huawei_portrait_valid = xdremux_verify_huawei_portrait_output(
                context->input_path.c_str());
            return;
        }
        case AsyncContext::Operation::MOTION_INSPECT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_motion_photo_inspect(context->input_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_motion_photo_inspect returned a null report");
                return;
            }
            context->motion_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::MOTION_SPLIT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_motion_photo_split(
                    context->input_path.c_str(), context->output_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_motion_photo_split returned a null report");
                return;
            }
            context->motion_split_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::MOTION_EXTRACT_STILL: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_motion_photo_extract_still(
                    context->input_path.c_str(), context->output_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_motion_photo_extract_still returned a null report");
                return;
            }
            context->motion_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::LIVE_PHOTO_MAKE: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_make_live_photo(
                    context->input_path.c_str(), context->still_path.c_str(), context->output_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_make_live_photo returned a null report");
                return;
            }
            context->live_photo_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::LIVE_PHOTO_BUNDLE_MAKE: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_make_live_photo_bundle(
                    context->input_path.c_str(), context->still_path.c_str(), context->output_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_make_live_photo_bundle returned a null report");
                return;
            }
            context->live_photo_json.assign(value.get());
            return;
        }
        case AsyncContext::Operation::LIVE_PHOTO_PAIR_VALID: {
            context->live_photo_pair_valid = xdremux_live_photo_pair_valid(
                context->input_path.c_str(), context->output_path.c_str()) == 1;
            return;
        }
        case AsyncContext::Operation::LIVE_PHOTO_BUNDLE_VALID: {
            context->bool_result = xdremux_live_photo_bundle_valid(context->input_path.c_str()) == 1;
            return;
        }
        case AsyncContext::Operation::MOVING_VIDEO:
            context->video = prepare_moving_photo_video(context->input_path, context->output_path);
            return;
        case AsyncContext::Operation::PLAN_OUTPUT: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_plan_output(context->input_path.c_str(), context->config_json.c_str()));
            if (!value) {
                set_error(*context, "xdremux_plan_output returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::CONVERT_PIPELINE: {
            std::unique_ptr<char, RustStringDeleter> value(xdremux_convert_pipeline(
                context->input_path.c_str(),
                context->output_path.c_str(),
                context->config_json.c_str(),
                context->progress_handle));
            if (!value) {
                set_error(*context, "xdremux_convert_pipeline returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::VERIFY_OUTPUT: {
            context->bool_result = xdremux_verify_output(context->input_path.c_str());
            return;
        }
        case AsyncContext::Operation::VERIFY_HDR_JPEG_OUTPUT: {
            context->bool_result = xdremux_verify_hdr_jpeg_output(context->input_path.c_str());
            return;
        }
        case AsyncContext::Operation::VERIFY_STYLES3_OUTPUT: {
            context->bool_result = xdremux_verify_styles3_output(context->input_path.c_str());
            return;
        }
        case AsyncContext::Operation::VERIFY_PORTRAIT_OUTPUT: {
            context->bool_result = xdremux_verify_portrait_output(context->input_path.c_str());
            return;
        }
        case AsyncContext::Operation::DISCOVER_APPLE_LIVE_MOVIE: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_discover_apple_live_movie(context->still_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_discover_apple_live_movie returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::VERIFY_APPLE_LIVE_PAIR: {
            std::unique_ptr<char, RustStringDeleter> value(
                xdremux_verify_apple_live_pair(context->still_path.c_str(), context->movie_path.c_str()));
            if (!value) {
                set_error(*context, "xdremux_verify_apple_live_pair returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::EXPORT_GOOGLE_MOTION_PHOTO: {
            std::unique_ptr<char, RustStringDeleter> value(xdremux_export_google_motion_photo_with_quality(
                context->still_path.c_str(),
                context->movie_path.c_str(),
                context->output_path.c_str(),
                context->target.c_str(),
                context->jpeg_quality));
            if (!value) {
                set_error(*context, "xdremux_export_google_motion_photo_with_quality returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::VERIFY_GOOGLE_MOTION_PHOTO_OUTPUT: {
            context->bool_result = xdremux_verify_google_motion_photo_output(
                context->input_path.c_str(), context->target.c_str());
            return;
        }
        case AsyncContext::Operation::PAIR_APPLE_LIVE_MOVIE: {
            std::unique_ptr<char, RustStringDeleter> value(xdremux_pair_apple_live_movie(
                context->still_path.c_str(),
                context->movie_path.c_str(),
                context->bundle_flag));
            if (!value) {
                set_error(*context, "xdremux_pair_apple_live_movie returned a null report");
                return;
            }
            context->json_result.assign(value.get());
            return;
        }
        case AsyncContext::Operation::CLASSIFY: {
            ClassificationResultGuard result;
            result.value = xdremux_classify(context->input_path.c_str());
            result.owns_result = true;

            // Copy every owned field before the by-value result is released.
            // std::optional preserves null versus an empty C string.
            context->classification.mode_key = copy_optional_string(result.value.mode_key);
            context->classification.folder_name = copy_optional_string(result.value.folder_name);
            context->classification.status = copy_optional_string(result.value.status);
            context->classification.raw_user_comment = copy_optional_string(result.value.raw_user_comment);
            context->classification.has_tag_flags = result.value.has_tag_flags;
            context->classification.tag_flags = result.value.tag_flags;
            context->classification.unknown_flags = result.value.unknown_flags;
            context->classification.hdr_kind = copy_optional_string(result.value.hdr_kind);
            context->classification.family = copy_optional_string(result.value.family);
            return;
        }
        case AsyncContext::Operation::CONVERT: {
            // Keep the Rust result guard in a tight scope. The post-process
            // functions do not consume the result struct, and must never
            // bypass its matching free function on success or failure.
            bool conversion_success = false;
            {
                ConversionResultGuard result;
                result.value = xdremux_convert_with_progress(
                    context->input_path.c_str(),
                    context->output_path.c_str(),
                    &context->config,
                    context->progress_handle);
                result.owns_result = true;
                context->conversion.success = result.value.success;
                context->conversion.mode = copy_optional_string(result.value.mode);
                context->conversion.family = copy_optional_string(result.value.family);
                context->conversion.edr_scale = result.value.edr_scale;
                context->conversion.gain_map_max = result.value.gain_map_max;
                context->conversion.error_message = copy_optional_string(result.value.error_message);
                conversion_success = result.value.success;
            }
            if (!conversion_success) {
                return;
            }

            // Keep the post-process stages and structural checks in the same
            // core lock as Rust conversion. The queue only renames this
            // temporary path after this helper succeeds.
            const xdremux_bridge::Ps3PipelineOptions pipeline_options{
                context->ps3.enabled,
                context->ps3.grain_seed,
                context->config.apple_photographic_styles != 0 || context->ps3.enabled,
                context->config.apple_portrait != 0,
            };
            const xdremux_bridge::Ps3PipelineCallbacks pipeline_callbacks{
                xdremux_inject_texture_styles,
                xdremux_inject_semantic_mattes,
                xdremux_verify_styles_output,
                xdremux_verify_portrait_output,
            };
            std::string pipeline_error;
            if (!xdremux_bridge::run_ps3_pipeline(
                    context->output_path.c_str(),
                    pipeline_options,
                    pipeline_callbacks,
                    pipeline_error)) {
                set_error(*context, pipeline_error.c_str());
                return;
            }
            return;
        }
        }
        set_error(*context, "unknown native operation");
    } catch (const std::exception &error) {
        set_error(*context, error.what());
    } catch (...) {
        set_error(*context, "native xdremux operation failed");
    }
}

void reject_with_message(napi_env env, napi_deferred deferred, const char *message)
{
    napi_value value = nullptr;
    if (napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &value) != napi_ok) {
        napi_get_undefined(env, &value);
    }
    napi_reject_deferred(env, deferred, value);
}

bool set_optional_string(napi_env env, napi_value object, const char *name,
                         const std::optional<std::string> &value)
{
    napi_value js_value = nullptr;
    if (value.has_value()) {
        if (napi_create_string_utf8(env, value->c_str(), NAPI_AUTO_LENGTH, &js_value) != napi_ok) {
            return false;
        }
    } else {
        if (napi_get_null(env, &js_value) != napi_ok) {
            return false;
        }
    }
    return napi_set_named_property(env, object, name, js_value) == napi_ok;
}

bool set_bool(napi_env env, napi_value object, const char *name, bool value)
{
    napi_value js_value = nullptr;
    if (napi_get_boolean(env, value, &js_value) != napi_ok) {
        return false;
    }
    return napi_set_named_property(env, object, name, js_value) == napi_ok;
}

bool set_bigint(napi_env env, napi_value object, const char *name, std::uint64_t value)
{
    napi_value js_value = nullptr;
    if (napi_create_bigint_uint64(env, value, &js_value) != napi_ok) {
        return false;
    }
    return napi_set_named_property(env, object, name, js_value) == napi_ok;
}

bool set_double(napi_env env, napi_value object, const char *name, double value)
{
    napi_value js_value = nullptr;
    if (napi_create_double(env, value, &js_value) != napi_ok) {
        return false;
    }
    return napi_set_named_property(env, object, name, js_value) == napi_ok;
}

bool set_uint32(napi_env env, napi_value object, const char *name, std::uint32_t value)
{
    napi_value js_value = nullptr;
    if (napi_create_uint32(env, value, &js_value) != napi_ok) {
        return false;
    }
    return napi_set_named_property(env, object, name, js_value) == napi_ok;
}

napi_value make_classification(napi_env env, const ClassificationCopy &classification, napi_status &status)
{
    napi_value object = nullptr;
    status = napi_create_object(env, &object);
    if (status != napi_ok) {
        return nullptr;
    }
    if (!set_optional_string(env, object, "modeKey", classification.mode_key) ||
        !set_optional_string(env, object, "folderName", classification.folder_name) ||
        !set_optional_string(env, object, "status", classification.status) ||
        !set_optional_string(env, object, "rawUserComment", classification.raw_user_comment) ||
        !set_bool(env, object, "hasTagFlags", classification.has_tag_flags)) {
        status = napi_generic_failure;
        return nullptr;
    }
    // BigInt keeps the Rust u64 values lossless in ArkTS/JavaScript.
    if (!set_bigint(env, object, "tagFlags", classification.tag_flags) ||
        !set_bigint(env, object, "unknownFlags", classification.unknown_flags) ||
        !set_optional_string(env, object, "hdrKind", classification.hdr_kind) ||
        !set_optional_string(env, object, "family", classification.family)) {
        status = napi_generic_failure;
        return nullptr;
    }
    status = napi_ok;
    return object;
}

napi_value make_conversion(napi_env env, const ConversionCopy &conversion, napi_status &status)
{
    napi_value object = nullptr;
    status = napi_create_object(env, &object);
    if (status != napi_ok) {
        return nullptr;
    }
    if (!set_bool(env, object, "success", conversion.success) ||
        !set_optional_string(env, object, "mode", conversion.mode) ||
        !set_optional_string(env, object, "family", conversion.family) ||
        !set_double(env, object, "edrScale", conversion.edr_scale) ||
        !set_double(env, object, "gainMapMax", conversion.gain_map_max) ||
        !set_optional_string(env, object, "errorMessage", conversion.error_message)) {
        status = napi_generic_failure;
        return nullptr;
    }
    status = napi_ok;
    return object;
}

napi_value make_progress(napi_env env, std::uint32_t stage, std::uint32_t current,
                         std::uint32_t total, napi_status &status)
{
    napi_value object = nullptr;
    status = napi_create_object(env, &object);
    if (status != napi_ok) {
        return nullptr;
    }
    if (!set_uint32(env, object, "stage", stage) ||
        !set_uint32(env, object, "current", current) ||
        !set_uint32(env, object, "total", total)) {
        status = napi_generic_failure;
        return nullptr;
    }
    status = napi_ok;
    return object;
}

void complete_operation(napi_env env, napi_status status, void *data)
{
    std::unique_ptr<AsyncContext> context(static_cast<AsyncContext *>(data));
    if (status != napi_ok && !context->failed) {
        set_error(*context, "native async work failed");
    }

    if (context->failed) {
        reject_with_message(env, context->deferred, context->error_message.data());
    } else if (context->operation == AsyncContext::Operation::MOVING_VIDEO) {
        const auto &probe = context->video;
        napi_value value = nullptr;
        if (napi_create_object(env, &value) != napi_ok ||
            !set_uint32(env, value, "durationMs", probe.durationMs)) {
            reject_with_message(env, context->deferred, "无法创建视频信息");
        } else if (probe.durationMs > 10000) {
            set_optional_string(env, value, "code", std::string("VIDEO_TOO_LONG"));
            set_optional_string(env, value, "message", std::string("超过鸿蒙动态照片 10 秒上限，可改存为普通照片和视频"));
            napi_reject_deferred(env, context->deferred, value);
        } else if (set_uint32(env, value, "width", probe.width) &&
                   set_uint32(env, value, "height", probe.height) &&
                   set_bool(env, value, "hasAudio", probe.hasAudio) &&
                   set_bool(env, value, "remuxed", probe.remuxed) &&
                   set_optional_string(env, value, "mime", probe.mime) &&
                   set_optional_string(env, value, "warning", probe.warning)) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "无法返回视频信息");
        }
    } else if (context->operation == AsyncContext::Operation::VERSION) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->version.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create version result");
        }
    } else if (context->operation == AsyncContext::Operation::INSPECT) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->details_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create photo details result");
        }
    } else if (context->operation == AsyncContext::Operation::HUAWEI_INSPECT) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->huawei_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Huawei inspection result");
        }
    } else if (context->operation == AsyncContext::Operation::DIAGNOSE_PORTRAIT) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->portrait_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create portrait diagnostic result");
        }
    } else if (context->operation == AsyncContext::Operation::REMUX_HUAWEI_PORTRAIT) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->huawei_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Huawei portrait conversion result");
        }
    } else if (context->operation == AsyncContext::Operation::ATTACH_STYLE_LAYERS) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->style_layers_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create style layer result");
        }
    } else if (context->operation == AsyncContext::Operation::VERIFY_HUAWEI_PORTRAIT) {
        napi_value value = nullptr;
        if (napi_get_boolean(env, context->huawei_portrait_valid, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Huawei portrait validation result");
        }
    } else if (context->operation == AsyncContext::Operation::MOTION_INSPECT ||
               context->operation == AsyncContext::Operation::MOTION_EXTRACT_STILL) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->motion_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Motion Photo result");
        }
    } else if (context->operation == AsyncContext::Operation::MOTION_SPLIT) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->motion_split_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Motion Photo split result");
        }
    } else if (context->operation == AsyncContext::Operation::LIVE_PHOTO_MAKE ||
               context->operation == AsyncContext::Operation::LIVE_PHOTO_BUNDLE_MAKE) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->live_photo_json.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Live Photo pair result");
        }
    } else if (context->operation == AsyncContext::Operation::LIVE_PHOTO_PAIR_VALID) {
        napi_value value = nullptr;
        if (napi_get_boolean(env, context->live_photo_pair_valid, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create Live Photo validation result");
        }
    } else if (context->operation == AsyncContext::Operation::PLAN_OUTPUT ||
               context->operation == AsyncContext::Operation::CONVERT_PIPELINE ||
               context->operation == AsyncContext::Operation::DISCOVER_APPLE_LIVE_MOVIE ||
               context->operation == AsyncContext::Operation::VERIFY_APPLE_LIVE_PAIR ||
               context->operation == AsyncContext::Operation::EXPORT_GOOGLE_MOTION_PHOTO ||
               context->operation == AsyncContext::Operation::PAIR_APPLE_LIVE_MOVIE) {
        napi_value value = nullptr;
        if (napi_create_string_utf8(env, context->json_result.c_str(), NAPI_AUTO_LENGTH, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create JSON operation result");
        }
    } else if (context->operation == AsyncContext::Operation::LIVE_PHOTO_BUNDLE_VALID ||
               context->operation == AsyncContext::Operation::VERIFY_OUTPUT ||
               context->operation == AsyncContext::Operation::VERIFY_HDR_JPEG_OUTPUT ||
               context->operation == AsyncContext::Operation::VERIFY_STYLES3_OUTPUT ||
               context->operation == AsyncContext::Operation::VERIFY_PORTRAIT_OUTPUT ||
               context->operation == AsyncContext::Operation::VERIFY_GOOGLE_MOTION_PHOTO_OUTPUT) {
        napi_value value = nullptr;
        if (napi_get_boolean(env, context->bool_result, &value) == napi_ok) {
            napi_resolve_deferred(env, context->deferred, value);
        } else {
            reject_with_message(env, context->deferred, "unable to create verification result");
        }
    } else {
        napi_status result_status = napi_ok;
        napi_value result = nullptr;
        if (context->operation == AsyncContext::Operation::CLASSIFY) {
            result = make_classification(env, context->classification, result_status);
        } else {
            result = make_conversion(env, context->conversion, result_status);
        }
        if (result_status == napi_ok && result != nullptr) {
            napi_resolve_deferred(env, context->deferred, result);
        } else {
            reject_with_message(
                env,
                context->deferred,
                context->operation == AsyncContext::Operation::CLASSIFY
                    ? "unable to create classification result"
                    : "unable to create conversion result");
        }
    }

    napi_delete_async_work(env, context->async_work);
}

void release_unqueued_progress(AsyncContext *context) noexcept
{
    if (context != nullptr && context->progress_handle != 0) {
        xdremux_progress_end(context->progress_handle);
        context->progress_handle = 0;
    }
}

napi_value queue_operation(napi_env env, AsyncContext *context)
{
    napi_value promise = nullptr;
    if (napi_create_promise(env, &context->deferred, &promise) != napi_ok) {
        release_unqueued_progress(context);
        delete context;
        napi_throw_error(env, nullptr, "unable to create native promise");
        return nullptr;
    }

    napi_value resource_name = nullptr;
    if (napi_create_string_utf8(env, "XdRemuxNative", NAPI_AUTO_LENGTH, &resource_name) != napi_ok ||
        napi_create_async_work(env, nullptr, resource_name, execute_operation, complete_operation, context,
                               &context->async_work) != napi_ok) {
        release_unqueued_progress(context);
        delete context;
        napi_throw_error(env, nullptr, "unable to create native async work");
        return nullptr;
    }
    if (napi_queue_async_work(env, context->async_work) != napi_ok) {
        napi_delete_async_work(env, context->async_work);
        release_unqueued_progress(context);
        delete context;
        napi_throw_error(env, nullptr, "unable to queue native async work");
        return nullptr;
    }
    return promise;
}

napi_value version(napi_env env, napi_callback_info)
{
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::VERSION;
    return queue_operation(env, context);
}

napi_value classify(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "classify(path) requires one filesystem path");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::CLASSIFY;
    try {
        if (!read_string(env, args[0], context->input_path) || context->input_path.empty()) {
            delete context;
            napi_throw_type_error(env, nullptr, "classify(path) requires a non-empty filesystem path");
            return nullptr;
        }
        if (context->input_path.find('\0') != std::string::npos ||
            context->input_path.find("://") != std::string::npos) {
            delete context;
            napi_throw_type_error(env, nullptr, "classify(path) requires a local filesystem path, not a URI");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read classify path");
        return nullptr;
    }
    return queue_operation(env, context);
}

bool read_local_path(napi_env env, napi_value value, std::string &output)
{
    try {
        if (!read_string(env, value, output) || output.empty()) {
            return false;
        }
        return output.find('\0') == std::string::npos &&
               output.find("://") == std::string::npos;
    } catch (...) {
        return false;
    }
}

bool read_uint8_property(napi_env env, napi_value object, const char *name, std::uint8_t &output)
{
    napi_value value = nullptr;
    double number = 0.0;
    if (napi_get_named_property(env, object, name, &value) != napi_ok ||
        napi_get_value_double(env, value, &number) != napi_ok ||
        !std::isfinite(number) || number < 0.0 || number > 255.0 ||
        std::floor(number) != number) {
        return false;
    }
    output = static_cast<std::uint8_t>(number);
    return true;
}

std::uint64_t stable_grain_seed(const std::string &input_path) noexcept
{
    // This is the byte-oriented fallback for callers older than the optional
    // JS options object. Current ArkTS callers pass the matching UTF-16 seed,
    // but the fallback remains deterministic across native process launches.
    std::uint64_t hash = 0;
    for (const unsigned char byte : input_path) {
        hash = (hash * 31ULL + static_cast<std::uint64_t>(byte)) & 0x7fffffffULL;
    }
    return hash;
}

bool read_optional_bool_property(
    napi_env env,
    napi_value object,
    const char *name,
    bool &output)
{
    bool has_property = false;
    if (napi_has_named_property(env, object, name, &has_property) != napi_ok) {
        return false;
    }
    if (!has_property) {
        output = false;
        return true;
    }
    napi_value value = nullptr;
    return napi_get_named_property(env, object, name, &value) == napi_ok &&
           napi_get_value_bool(env, value, &output) == napi_ok;
}

bool read_optional_seed_property(
    napi_env env,
    napi_value object,
    const char *name,
    bool &present,
    std::uint64_t &output)
{
    present = false;
    bool has_property = false;
    if (napi_has_named_property(env, object, name, &has_property) != napi_ok) {
        return false;
    }
    if (!has_property) {
        return true;
    }
    napi_value value = nullptr;
    double number = 0.0;
    if (napi_get_named_property(env, object, name, &value) != napi_ok ||
        napi_get_value_double(env, value, &number) != napi_ok ||
        !std::isfinite(number) || number < 0.0 ||
        number > 9007199254740991.0 || std::floor(number) != number) {
        return false;
    }
    present = true;
    output = static_cast<std::uint64_t>(number);
    return true;
}

bool read_ps3_options(
    napi_env env,
    napi_value value,
    const std::string &input_path,
    Ps3Options &options)
{
    options = Ps3Options{};
    if (value == nullptr) {
        return true;
    }
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok) {
        return false;
    }
    if (type == napi_undefined || type == napi_null) {
        return true;
    }
    if (type != napi_object ||
        !read_optional_bool_property(env, value, "applePhotographicStyles3", options.enabled)) {
        return false;
    }
    bool seed_present = false;
    if (!read_optional_seed_property(env, value, "grainSeed", seed_present, options.grain_seed)) {
        return false;
    }
    if (options.enabled && !seed_present) {
        options.grain_seed = stable_grain_seed(input_path);
    }
    return true;
}

bool read_convert_config(napi_env env, napi_value value, XdremuxConvertConfig &config)
{
    std::uint8_t strict_tmap = 0;
    bool has_strict_tmap = false;
    if (napi_has_named_property(env, value, "strictTmap", &has_strict_tmap) != napi_ok) {
        return false;
    }
    if (has_strict_tmap && !read_uint8_property(env, value, "strictTmap", strict_tmap)) {
        return false;
    }
    if (!read_uint8_property(env, value, "oppoCompat", config.oppo_compat) ||
        !read_uint8_property(env, value, "oppoCameraTail", config.oppo_camera_tail) ||
        !read_uint8_property(env, value, "applePhotographicStyles",
                             config.apple_photographic_styles) ||
        !read_uint8_property(env, value, "applePortrait", config.apple_portrait)) {
        return false;
    }
    // Keep the native boundary aligned with the Rust config's documented
    // domains instead of allowing arbitrary byte values from JS. `strict_tmap`
    // is kept at offset 2 for C ABI layout compatibility and always ignored
    // (normalized to 0).
    config.strict_tmap = 0;
    const bool compat_valid = config.oppo_compat <= 6;
    const bool tail_valid = config.oppo_camera_tail <= 9 || config.oppo_camera_tail == 255;
    const bool flags_valid = (!has_strict_tmap || strict_tmap == 0 || strict_tmap == 1) &&
                             config.apple_photographic_styles <= 2 &&
                             (config.apple_portrait == 0 || config.apple_portrait == 1);
    return compat_valid && tail_valid && flags_valid;
}

napi_value inspect(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "inspect(path) requires one filesystem path");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::INSPECT;
    try {
        if (!read_local_path(env, args[0], context->input_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "inspect(path) requires a local filesystem path");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read inspect path");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value huawei_inspect(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "huaweiInspect(path) requires one filesystem path");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::HUAWEI_INSPECT;
    if (!read_local_path(env, args[0], context->input_path)) {
        delete context;
        napi_throw_type_error(env, nullptr, "huaweiInspect requires a local filesystem path");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value diagnose_portrait(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "diagnosePortrait(path) requires one filesystem path");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::DIAGNOSE_PORTRAIT;
    if (!read_local_path(env, args[0], context->input_path)) {
        delete context;
        napi_throw_type_error(env, nullptr, "diagnosePortrait requires a local filesystem path");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value remux_huawei_portrait(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "remuxHuaweiPortrait(inputPath, outputPath) requires two paths");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::REMUX_HUAWEI_PORTRAIT;
    if (!read_local_path(env, args[0], context->input_path) ||
        !read_local_path(env, args[1], context->output_path) ||
        context->input_path == context->output_path) {
        delete context;
        napi_throw_type_error(env, nullptr, "remuxHuaweiPortrait requires distinct local paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value attach_style_layers(napi_env env, napi_callback_info info)
{
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4) {
        napi_throw_type_error(env, nullptr, "attachStyleLayers(inputPath, outputPath, grainSeed, flags) requires four arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::ATTACH_STYLE_LAYERS;
    std::uint32_t grain_seed = 0;
    if (!read_local_path(env, args[0], context->input_path) ||
        !read_local_path(env, args[1], context->output_path) ||
        context->input_path == context->output_path ||
        napi_get_value_uint32(env, args[2], &grain_seed) != napi_ok ||
        napi_get_value_uint32(env, args[3], &context->style_layer_flags) != napi_ok ||
        context->style_layer_flags == 0 || context->style_layer_flags > 7) {
        delete context;
        napi_throw_type_error(env, nullptr, "attachStyleLayers arguments are invalid");
        return nullptr;
    }
    context->grain_seed = grain_seed;
    return queue_operation(env, context);
}

napi_value verify_huawei_portrait(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "verifyHuaweiPortraitOutput(path) requires one path");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::VERIFY_HUAWEI_PORTRAIT;
    if (!read_local_path(env, args[0], context->input_path)) {
        delete context;
        napi_throw_type_error(env, nullptr, "verifyHuaweiPortraitOutput requires a local path");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value motion_inspect(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "motionInspect(path) requires one filesystem path");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::MOTION_INSPECT;
    try {
        if (!read_local_path(env, args[0], context->input_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "motionInspect(path) requires a local filesystem path");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read Motion Photo path");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value motion_split(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "motionSplit(path, outputDirectory) requires two filesystem paths");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::MOTION_SPLIT;
    try {
        if (!read_local_path(env, args[0], context->input_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "motionSplit requires a local input filesystem path");
            return nullptr;
        }
        if (!read_local_path(env, args[1], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "motionSplit requires a local output directory path");
            return nullptr;
        }
        if (context->input_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "motionSplit output directory must differ from input");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read Motion Photo split paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value motion_extract_still(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "motionExtractStill(inputPath, outputPath) requires two paths");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::MOTION_EXTRACT_STILL;
    if (!read_local_path(env, args[0], context->input_path) ||
        !read_local_path(env, args[1], context->output_path) ||
        context->input_path == context->output_path) {
        delete context;
        napi_throw_type_error(env, nullptr, "motionExtractStill requires distinct local paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value live_photo_make(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
        napi_throw_type_error(env, nullptr, "livePhotoMake(sourcePath, stillPath, outputDirectory) requires three filesystem paths");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::LIVE_PHOTO_MAKE;
    try {
        if (!read_local_path(env, args[0], context->input_path) ||
            !read_local_path(env, args[1], context->still_path) ||
            !read_local_path(env, args[2], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoMake requires three local filesystem paths");
            return nullptr;
        }
        if (context->input_path == context->still_path || context->input_path == context->output_path ||
            context->still_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoMake input paths and output directory must be distinct");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read Live Photo pair paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value live_photo_bundle_make(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
        napi_throw_type_error(env, nullptr, "livePhotoBundleMake(stillPath, movPath, bundlePath) requires three filesystem paths");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    // input_path = paired still, still_path = paired MOV, output_path = <stem>.pvt directory.
    context->operation = AsyncContext::Operation::LIVE_PHOTO_BUNDLE_MAKE;
    try {
        if (!read_local_path(env, args[0], context->input_path) ||
            !read_local_path(env, args[1], context->still_path) ||
            !read_local_path(env, args[2], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoBundleMake requires three local filesystem paths");
            return nullptr;
        }
        if (context->input_path == context->still_path || context->input_path == context->output_path ||
            context->still_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoBundleMake paths must be distinct");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read Live Photo bundle paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value live_photo_pair_valid(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "livePhotoPairValid(stillPath, movPath) requires two filesystem paths");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::LIVE_PHOTO_PAIR_VALID;
    try {
        if (!read_local_path(env, args[0], context->input_path) ||
            !read_local_path(env, args[1], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoPairValid requires two local filesystem paths");
            return nullptr;
        }
        if (context->input_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "livePhotoPairValid paths must be distinct");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read Live Photo validation paths");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value convert(napi_env env, napi_callback_info info)
{
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
        (argc != 4 && argc != 5)) {
        napi_throw_type_error(
            env,
            nullptr,
            "convert(inputPath, outputPath, config, progressHandle, options?) requires four or five arguments");
        return nullptr;
    }

    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::CONVERT;
    try {
        if (!read_local_path(env, args[0], context->input_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert requires a local input filesystem path");
            return nullptr;
        }
        if (!read_local_path(env, args[1], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert requires a local output filesystem path");
            return nullptr;
        }
        if (context->input_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert output must differ from input");
            return nullptr;
        }
        if (!read_convert_config(env, args[2], context->config)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert requires a complete u8 configuration snapshot");
            return nullptr;
        }
        if (napi_get_value_uint32(env, args[3], &context->progress_handle) != napi_ok ||
            context->progress_handle == 0) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert requires a live progress handle");
            return nullptr;
        }
        if (argc == 5 && !read_ps3_options(env, args[4], context->input_path, context->ps3)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convert PS3 options are invalid");
            return nullptr;
        }
        if (context->ps3.enabled) {
            // PS3's 2026 texture contract is an extension of the 2023 Apple
            // styles graph. Encoding 2 here tells Rust to either generate
            // Styles 2 or keep an existing Styles 2 graph before appending PS3.
            context->config.apple_photographic_styles = 2;
            context->config.oppo_compat = 0;
            context->config.oppo_camera_tail = 0;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read convert arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value progress_begin(napi_env env, napi_callback_info)
{
    const std::uint32_t handle = xdremux_progress_begin();
    napi_value result = nullptr;
    if (napi_create_uint32(env, handle, &result) != napi_ok) {
        // JS never received this handle, so clean it up at the native boundary.
        xdremux_progress_end(handle);
        napi_throw_error(env, nullptr, "unable to create progress handle");
        return nullptr;
    }
    return result;
}

napi_value progress_read(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "progressRead(handle) requires one handle");
        return nullptr;
    }
    std::uint32_t handle = 0;
    if (napi_get_value_uint32(env, args[0], &handle) != napi_ok || handle == 0) {
        napi_throw_type_error(env, nullptr, "progressRead(handle) requires a non-zero handle");
        return nullptr;
    }

    // This path intentionally does not take g_core_mutex: Rust progress
    // registry reads must remain responsive while conversion owns that mutex.
    std::uint32_t values[3] = {0, 0, 0};
    xdremux_read_progress_for(handle, values);
    napi_status status = napi_ok;
    napi_value result = make_progress(env, values[0], values[1], values[2], status);
    if (status != napi_ok || result == nullptr) {
        napi_throw_error(env, nullptr, "unable to create progress result");
        return nullptr;
    }
    return result;
}

napi_value progress_end(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "progressEnd(handle) requires one handle");
        return nullptr;
    }
    std::uint32_t handle = 0;
    if (napi_get_value_uint32(env, args[0], &handle) != napi_ok || handle == 0) {
        napi_throw_type_error(env, nullptr, "progressEnd(handle) requires a non-zero handle");
        return nullptr;
    }
    xdremux_progress_end(handle);
    napi_value result = nullptr;
    if (napi_get_undefined(env, &result) != napi_ok) {
        napi_throw_error(env, nullptr, "unable to create progress end result");
        return nullptr;
    }
    return result;
}

napi_value progress_cancel(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, "progressCancel(handle) requires one handle");
        return nullptr;
    }
    std::uint32_t handle = 0;
    if (napi_get_value_uint32(env, args[0], &handle) != napi_ok) {
        napi_throw_type_error(env, nullptr, "progressCancel(handle) requires a numeric handle");
        return nullptr;
    }
    // Lock-free atomic cancel; zero handle is ignored safely.
    xdremux_progress_cancel(handle);
    napi_value result = nullptr;
    if (napi_get_undefined(env, &result) != napi_ok) {
        napi_throw_error(env, nullptr, "unable to create progress cancel result");
        return nullptr;
    }
    return result;
}

napi_value queue_single_path_operation(
    napi_env env,
    napi_callback_info info,
    AsyncContext::Operation operation,
    const char *signature,
    bool use_still_path)
{
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) {
        napi_throw_type_error(env, nullptr, signature);
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = operation;
    try {
        std::string &dest = use_still_path ? context->still_path : context->input_path;
        if (!read_local_path(env, args[0], dest)) {
            delete context;
            napi_throw_type_error(env, nullptr, signature);
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read path argument");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value live_photo_bundle_valid(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::LIVE_PHOTO_BUNDLE_VALID,
        "livePhotoBundleValid(bundlePath) requires one local filesystem path",
        false);
}

napi_value verify_output(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::VERIFY_OUTPUT,
        "verifyOutput(path) requires one local filesystem path",
        false);
}

napi_value verify_hdr_jpeg_output(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::VERIFY_HDR_JPEG_OUTPUT,
        "verifyHdrJpegOutput(path) requires one local filesystem path",
        false);
}

napi_value verify_styles3_output(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::VERIFY_STYLES3_OUTPUT,
        "verifyStyles3Output(path) requires one local filesystem path",
        false);
}

napi_value verify_portrait_output(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::VERIFY_PORTRAIT_OUTPUT,
        "verifyPortraitOutput(path) requires one local filesystem path",
        false);
}

napi_value discover_apple_live_movie(napi_env env, napi_callback_info info)
{
    return queue_single_path_operation(
        env,
        info,
        AsyncContext::Operation::DISCOVER_APPLE_LIVE_MOVIE,
        "discoverAppleLiveMovie(stillPath) requires one local filesystem path",
        true);
}

napi_value prepare_video(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2]{};
    auto ctx = std::make_unique<AsyncContext>();
    ctx->operation = AsyncContext::Operation::MOVING_VIDEO;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2 ||
        !read_local_path(env, args[0], ctx->input_path) || !read_local_path(env, args[1], ctx->output_path) ||
        ctx->input_path == ctx->output_path || ctx->output_path.size() < 5 ||
        ctx->output_path.compare(ctx->output_path.size() - 4, 4, ".mp4") != 0) {
        napi_throw_type_error(env, nullptr, "prepareMovingPhotoVideo requires distinct input and .mp4 paths");
        return nullptr;
    }
    return queue_operation(env, ctx.release());
}

napi_value plan_output(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
        (argc != 1 && argc != 2)) {
        napi_throw_type_error(env, nullptr, "planOutput(inputPath, configJson?) requires one or two arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::PLAN_OUTPUT;
    try {
        if (!read_local_path(env, args[0], context->input_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "planOutput requires a local input filesystem path");
            return nullptr;
        }
        if (argc == 2 && !read_string(env, args[1], context->config_json)) {
            delete context;
            napi_throw_type_error(env, nullptr, "planOutput configJson must be a string");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read planOutput arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value convert_pipeline(napi_env env, napi_callback_info info)
{
    size_t argc = 4;
    napi_value args[4] = {nullptr, nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 4) {
        napi_throw_type_error(
            env,
            nullptr,
            "convertPipeline(inputPath, outputPath, configJson, progressHandle) requires four arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::CONVERT_PIPELINE;
    try {
        if (!read_local_path(env, args[0], context->input_path) ||
            !read_local_path(env, args[1], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convertPipeline requires local input and output paths");
            return nullptr;
        }
        if (context->input_path == context->output_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "convertPipeline output must differ from input");
            return nullptr;
        }
        if (!read_string(env, args[2], context->config_json)) {
            delete context;
            napi_throw_type_error(env, nullptr, "convertPipeline configJson must be a string");
            return nullptr;
        }
        if (napi_get_value_uint32(env, args[3], &context->progress_handle) != napi_ok ||
            context->progress_handle == 0) {
            delete context;
            napi_throw_type_error(env, nullptr, "convertPipeline requires a live progress handle");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read convertPipeline arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value verify_apple_live_pair(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(env, nullptr, "verifyAppleLivePair(stillPath, moviePath) requires two local paths");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::VERIFY_APPLE_LIVE_PAIR;
    try {
        if (!read_local_path(env, args[0], context->still_path) ||
            !read_local_path(env, args[1], context->movie_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "verifyAppleLivePair requires two local paths");
            return nullptr;
        }
        if (context->still_path == context->movie_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "verifyAppleLivePair paths must be distinct");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read verifyAppleLivePair arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value export_google_motion_photo(napi_env env, napi_callback_info info)
{
    size_t argc = 5;
    napi_value args[5] = {nullptr, nullptr, nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
        (argc != 4 && argc != 5)) {
        napi_throw_type_error(
            env,
            nullptr,
            "exportGoogleMotionPhoto(stillPath, moviePath, outputPath, target, jpegQuality?) requires four or five arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::EXPORT_GOOGLE_MOTION_PHOTO;
    try {
        if (!read_local_path(env, args[0], context->still_path) ||
            !read_local_path(env, args[1], context->movie_path) ||
            !read_local_path(env, args[2], context->output_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "exportGoogleMotionPhoto requires local still, movie, and output paths");
            return nullptr;
        }
        if (context->output_path == context->still_path || context->output_path == context->movie_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "exportGoogleMotionPhoto output must differ from inputs");
            return nullptr;
        }
        if (!read_string(env, args[3], context->target) || context->target.empty()) {
            delete context;
            napi_throw_type_error(env, nullptr, "exportGoogleMotionPhoto requires a target string");
            return nullptr;
        }
        if (argc == 5) {
            napi_valuetype value_type = napi_undefined;
            if (napi_typeof(env, args[4], &value_type) == napi_ok && value_type != napi_undefined) {
                double q = 95.0;
                if (napi_get_value_double(env, args[4], &q) != napi_ok ||
                    !std::isfinite(q) || q < 1.0 || q > 100.0 || std::floor(q) != q) {
                    delete context;
                    napi_throw_type_error(env, nullptr, "exportGoogleMotionPhoto jpegQuality must be an integer in 1..100");
                    return nullptr;
                }
                context->jpeg_quality = static_cast<std::uint8_t>(q);
            }
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read exportGoogleMotionPhoto arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value verify_google_motion_photo_output(napi_env env, napi_callback_info info)
{
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 2) {
        napi_throw_type_error(
            env,
            nullptr,
            "verifyGoogleMotionPhotoOutput(path, target) requires a path and target");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::VERIFY_GOOGLE_MOTION_PHOTO_OUTPUT;
    try {
        if (!read_local_path(env, args[0], context->input_path) ||
            !read_string(env, args[1], context->target) ||
            context->target.empty()) {
            delete context;
            napi_throw_type_error(env, nullptr, "verifyGoogleMotionPhotoOutput requires a local path and target");
            return nullptr;
        }
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read verifyGoogleMotionPhotoOutput arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value pair_apple_live_movie(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 3) {
        napi_throw_type_error(
            env,
            nullptr,
            "pairAppleLiveMovie(stillPath, sourceMoviePath, bundle) requires three arguments");
        return nullptr;
    }
    auto *context = new (std::nothrow) AsyncContext();
    if (context == nullptr) {
        napi_throw_error(env, nullptr, "unable to allocate native async context");
        return nullptr;
    }
    context->operation = AsyncContext::Operation::PAIR_APPLE_LIVE_MOVIE;
    try {
        if (!read_local_path(env, args[0], context->still_path) ||
            !read_local_path(env, args[1], context->movie_path)) {
            delete context;
            napi_throw_type_error(env, nullptr, "pairAppleLiveMovie requires local still and movie paths");
            return nullptr;
        }
        if (context->still_path == context->movie_path) {
            delete context;
            napi_throw_type_error(env, nullptr, "pairAppleLiveMovie paths must be distinct");
            return nullptr;
        }
        bool bundle = false;
        if (napi_get_value_bool(env, args[2], &bundle) != napi_ok) {
            delete context;
            napi_throw_type_error(env, nullptr, "pairAppleLiveMovie bundle argument must be a boolean");
            return nullptr;
        }
        context->bundle_flag = bundle ? 1 : 0;
    } catch (...) {
        delete context;
        napi_throw_error(env, nullptr, "unable to read pairAppleLiveMovie arguments");
        return nullptr;
    }
    return queue_operation(env, context);
}

napi_value initialize(napi_env env, napi_value exports)
{
    const napi_property_descriptor descriptors[] = {
        {"version", nullptr, version, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"classify", nullptr, classify, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"inspect", nullptr, inspect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"huaweiInspect", nullptr, huawei_inspect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagnosePortrait", nullptr, diagnose_portrait, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"remuxHuaweiPortrait", nullptr, remux_huawei_portrait, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"attachStyleLayers", nullptr, attach_style_layers, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyHuaweiPortraitOutput", nullptr, verify_huawei_portrait, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"motionInspect", nullptr, motion_inspect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"motionSplit", nullptr, motion_split, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"motionExtractStill", nullptr, motion_extract_still, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"livePhotoMake", nullptr, live_photo_make, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"livePhotoPairValid", nullptr, live_photo_pair_valid, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"livePhotoBundleMake", nullptr, live_photo_bundle_make, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"livePhotoBundleValid", nullptr, live_photo_bundle_valid, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"prepareMovingPhotoVideo", nullptr, prepare_video, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"planOutput", nullptr, plan_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"convertPipeline", nullptr, convert_pipeline, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyOutput", nullptr, verify_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyHdrJpegOutput", nullptr, verify_hdr_jpeg_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyStyles3Output", nullptr, verify_styles3_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyPortraitOutput", nullptr, verify_portrait_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"discoverAppleLiveMovie", nullptr, discover_apple_live_movie, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyAppleLivePair", nullptr, verify_apple_live_pair, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"exportGoogleMotionPhoto", nullptr, export_google_motion_photo, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"verifyGoogleMotionPhotoOutput", nullptr, verify_google_motion_photo_output, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pairAppleLiveMovie", nullptr, pair_apple_live_movie, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"convert", nullptr, convert, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"progressBegin", nullptr, progress_begin, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"progressRead", nullptr, progress_read, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"progressEnd", nullptr, progress_end, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"progressCancel", nullptr, progress_cancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferAbiVersion", nullptr, xdremux_transfer_napi::abi_version, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferCreate", nullptr, xdremux_transfer_napi::create, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferSubmit", nullptr, xdremux_transfer_napi::submit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferPoll", nullptr, xdremux_transfer_napi::poll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferStop", nullptr, xdremux_transfer_napi::stop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"transferRelease", nullptr, xdremux_transfer_napi::release, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    if (napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors) != napi_ok) {
        napi_throw_error(env, nullptr, "unable to define native module properties");
        return nullptr;
    }
    return exports;
}

} // namespace

extern "C" __attribute__((constructor)) void register_xdremux_native_module()
{
    static napi_module module = {
        1,
        0,
        nullptr,
        initialize,
        "entry",
        nullptr,
        {nullptr, nullptr, nullptr, nullptr},
    };
    napi_module_register(&module);
}
