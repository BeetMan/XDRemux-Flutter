#include "moving_photo_remux.h"

#include <multimedia/player_framework/native_avcodec_audiocodec.h>
#include <multimedia/player_framework/native_avdemuxer.h>
#include <multimedia/player_framework/native_avmuxer.h>
#include <algorithm>
#include <arpa/inet.h>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <stdexcept>
#include <unistd.h>
#include <vector>

namespace {
template <auto destroy, class T>
auto own(T *ptr)
{
    if (!ptr) throw std::runtime_error("无法创建媒体处理对象");
    return std::unique_ptr<T, decltype(destroy)>(ptr, destroy);
}

void check(OH_AVErrCode status, const char *action)
{
    if (status != AV_ERR_OK) throw std::runtime_error(std::string(action) + " (" + std::to_string(status) + ")");
}

struct File {
    int fd;
    File(const std::string &path, int flags) : fd(open(path.c_str(), flags, 0600))
    {
        if (fd < 0) throw std::runtime_error("无法打开实况视频文件");
    }
    ~File() { close(fd); }
};

int getInt(OH_AVFormat *fmt, const char *key)
{
    int value = 0;
    OH_AVFormat_GetIntValue(fmt, key, &value);
    return value;
}

OH_AVCodecBufferAttr attributes(OH_AVBuffer *buffer)
{
    OH_AVCodecBufferAttr attr{};
    check(OH_AVBuffer_GetBufferAttr(buffer, &attr), "读取样本属性失败");
    return attr;
}

bool read(OH_AVDemuxer *demux, int track, OH_AVBuffer *buffer)
{
    check(OH_AVDemuxer_ReadSampleBuffer(demux, track, buffer), "读取视频或音频样本失败");
    return !(attributes(buffer).flags & AVCODEC_BUFFER_FLAGS_EOS);
}

struct Packet {
    int64_t pts;
    std::vector<uint8_t> bytes;
};

// Buffer only the short audio track so encoder failure can be handled before muxer start.
std::vector<Packet> encodePcm(OH_AVDemuxer *demux, int track, OH_AVFormat *source,
                              OH_AVFormat *aac, OH_AVBuffer *scratch)
{
    int channels = getInt(source, OH_MD_KEY_AUD_CHANNEL_COUNT);
    if (getInt(source, OH_MD_KEY_AUD_SAMPLE_RATE) != 48000 || (channels != 1 && channels != 2) ||
        getInt(source, OH_MD_KEY_AUDIO_SAMPLE_FORMAT) != SAMPLE_S16LE) {
        throw std::runtime_error("不支持此 PCM 音频格式");
    }
    std::vector<uint8_t> pcm;
    int64_t start = 0;
    while (read(demux, track, scratch)) {
        auto attr = attributes(scratch);
        if (pcm.empty()) start = attr.pts;
        auto bytes = OH_AVBuffer_GetAddr(scratch) + attr.offset;
        pcm.insert(pcm.end(), bytes, bytes + attr.size);
    }
    if (pcm.empty()) throw std::runtime_error("音轨为空");
    auto codec = own<OH_AudioCodec_Destroy>(OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_AAC, true));
    auto enc = codec.get();
    OH_AVFormat_SetIntValue(aac, OH_MD_KEY_ENABLE_SYNC_MODE, 1);
    OH_AVFormat_SetIntValue(aac, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, SAMPLE_S16LE);
    OH_AVFormat_SetIntValue(aac, OH_MD_KEY_PROFILE, AAC_PROFILE_LC);
    OH_AVFormat_SetLongValue(aac, OH_MD_KEY_BITRATE, 128000);
    check(OH_AudioCodec_Configure(enc, aac), "配置 AAC 失败");
    check(OH_AudioCodec_Prepare(enc), "准备 AAC 失败");
    check(OH_AudioCodec_Start(enc), "启动 AAC 失败");
    std::vector<Packet> packets;
    const int frameBytes = channels * 2 * 1024;
    size_t pos = 0;
    bool draining = false;
    for (;;) {
        uint32_t index = 0;
        bool pushed = false;
        if (!draining) {
            auto result = OH_AudioCodec_QueryInputBuffer(enc, &index, 10000);
            if (result != AV_ERR_TRY_AGAIN_LATER) {
                check(result, "获取 AAC 输入失败");
                auto in = OH_AudioCodec_GetInputBuffer(enc, index);
                if (!in || OH_AVBuffer_GetCapacity(in) < frameBytes) throw std::runtime_error("AAC 输入缓冲不足");
                OH_AVCodecBufferAttr attr{};
                attr.pts = start + static_cast<int64_t>(pos) * 1000000 / (48000 * channels * 2);
                attr.size = std::min<size_t>(frameBytes, pcm.size() - pos);
                draining = attr.size == 0;
                if (draining) attr.flags = AVCODEC_BUFFER_FLAGS_EOS;
                else std::memcpy(OH_AVBuffer_GetAddr(in), pcm.data() + pos, attr.size);
                pos += attr.size;
                check(OH_AVBuffer_SetBufferAttr(in, &attr), "设置 AAC 样本失败");
                check(OH_AudioCodec_PushInputBuffer(enc, index), "提交 AAC 输入失败");
                pushed = true;
            }
        }
        auto result = OH_AudioCodec_QueryOutputBuffer(enc, &index, pushed ? 0 : 1000000);
        if (result == AV_ERR_STREAM_CHANGED || (pushed && result == AV_ERR_TRY_AGAIN_LATER)) continue;
        check(result, "获取 AAC 输出失败");
        auto out = OH_AudioCodec_GetOutputBuffer(enc, index);
        auto attr = attributes(out);
        if (attr.size > 0) {
            auto bytes = OH_AVBuffer_GetAddr(out) + attr.offset;
            if (attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA) {
                OH_AVFormat_SetBuffer(aac, OH_MD_KEY_CODEC_CONFIG, bytes, attr.size);
            } else {
                packets.push_back({attr.pts, {bytes, bytes + attr.size}});
            }
        }
        check(OH_AudioCodec_FreeOutputBuffer(enc, index), "释放 AAC 样本失败");
        if (attr.flags & AVCODEC_BUFFER_FLAGS_EOS) break;
    }
    OH_AudioCodec_Stop(enc);
    if (packets.empty()) throw std::runtime_error("AAC 编码无输出");
    return packets;
}

// Media Kit drops samples with decreasing PTS. Feed decode order and restore the
// composition offsets in the final MP4 sample table, after the mdat payload.
uint32_t word(const std::vector<uint8_t> &bytes, size_t pos)
{
    uint32_t value;
    if (pos + 4 > bytes.size()) throw std::runtime_error("MP4 时间表不完整");
    std::memcpy(&value, bytes.data() + pos, 4);
    return ntohl(value);
}

void put(std::vector<uint8_t> &bytes, size_t pos, uint32_t value)
{
    value = htonl(value);
    if (pos + 4 > bytes.size()) throw std::runtime_error("无法写入 MP4 时间表");
    std::memcpy(bytes.data() + pos, &value, 4);
}

size_t child(const std::vector<uint8_t> &bytes, size_t parent, const char *name)
{
    const auto end = parent + word(bytes, parent);
    for (auto pos = parent + 8; pos + 8 <= end;) {
        auto size = word(bytes, pos);
        if (size < 8 || pos + size > end || pos + size > bytes.size()) break;
        if (std::memcmp(bytes.data() + pos + 4, name, 4) == 0) return pos;
        pos += size;
    }
    throw std::runtime_error(std::string("MP4 缺少 ") + name);
}

std::vector<uint8_t> cleanAperture(int fd, int width, int height)
{
    const auto end = lseek(fd, 0, SEEK_END);
    for (off_t pos = 0; pos + 8 <= end;) {
        uint32_t header[2];
        if (pread(fd, header, 8, pos) != 8) break;
        auto size = ntohl(header[0]);
        if (size < 8 || pos + size > end) break;
        if (!std::memcmp(header + 1, "moov", 4)) {
            std::vector<uint8_t> bytes(size);
            if (pread(fd, bytes.data(), size, pos) != size) break;
            // Match the selected visual sample entry, not an Apple auxiliary track.
            for (size_t i = 4; i + 82 <= size; ++i) {
                if (std::memcmp(&bytes[i], "hvc1", 4) && std::memcmp(&bytes[i], "hev1", 4) &&
                    std::memcmp(&bytes[i], "avc1", 4)) continue;
                auto limit = i - 4 + word(bytes, i - 4);
                if (limit > size || word(bytes, i + 28) != (uint32_t(width) << 16 | uint32_t(height))) continue;
                for (auto box = i + 82; box + 8 <= limit;) {
                    auto length = word(bytes, box);
                    if (length < 8 || box + length > limit) break;
                    if (length == 40 && !std::memcmp(&bytes[box + 4], "clap", 4))
                        return {bytes.begin() + box, bytes.begin() + box + length};
                    box += length;
                }
            }
            break;
        }
        pos += size;
    }
    return {};
}

void restorePresentation(int fd, const std::vector<int64_t> &pts, const std::vector<uint8_t> &clap)
{
    off_t end = lseek(fd, 0, SEEK_END);
    off_t pos = 0;
    uint32_t header[2];
    while (pread(fd, header, 8, pos) == 8 && std::memcmp(header + 1, "moov", 4)) {
        if (ntohl(header[0]) < 8) throw std::runtime_error("无法定位 MP4 时间表");
        pos += ntohl(header[0]);
    }
    if (pos + 8 > end || pos + ntohl(header[0]) != end) throw std::runtime_error("MP4 尾部缺少 moov");
    std::vector<uint8_t> moov(end - pos);
    if (pread(fd, moov.data(), moov.size(), pos) != end - pos) throw std::runtime_error("读取 MP4 时间表失败");
    const size_t trak = child(moov, 0, "trak");
    const size_t mdia = child(moov, trak, "mdia");
    const size_t minf = child(moov, mdia, "minf");
    const size_t stbl = child(moov, minf, "stbl");
    const size_t stts = child(moov, stbl, "stts");
    const auto scale = word(moov, child(moov, mdia, "mdhd") + 20);
    if (word(moov, child(moov, stbl, "stsz") + 16) != pts.size())
        throw std::runtime_error("视频封装后帧数不一致");
    std::vector<int64_t> offsets;
    int64_t clock = 0;
    for (uint32_t i = 0; i < word(moov, stts + 12); ++i) {
        auto count = word(moov, stts + 16 + i * 8);
        auto delta = word(moov, stts + 20 + i * 8);
        while (count-- && offsets.size() < pts.size()) {
            offsets.push_back(std::llround((pts[offsets.size()] - pts.front()) * scale / 1e6) - clock);
            clock += delta;
        }
    }
    if (offsets.size() != pts.size()) throw std::runtime_error("MP4 解码时间表不完整");
    const auto shift = -(*std::min_element(offsets.begin(), offsets.end()));
    if (!clap.empty()) {
        const auto stsd = child(moov, stbl, "stsd");
        const auto entry = stsd + 16;
        const auto endEntry = entry + word(moov, entry);
        if (endEntry > stsd + word(moov, stsd)) throw std::runtime_error("视频描述不完整");
        for (auto box : {size_t(0), trak, mdia, minf, stbl, stsd, entry})
            put(moov, box, word(moov, box) + clap.size());
        moov.insert(moov.begin() + endEntry, clap.begin(), clap.end());
    }
    if (shift || *std::max_element(offsets.begin(), offsets.end()) > 1) {
        auto edit = child(moov, child(moov, trak, "edts"), "elst");
        if (word(moov, edit + 12) != 1) throw std::runtime_error("不支持此 MP4 剪辑时间表");
        put(moov, edit + 20, shift);
        auto insert = stbl + word(moov, stbl);
        uint32_t size = 16 + offsets.size() * 8;
        for (auto box : {size_t(0), trak, mdia, minf, stbl}) put(moov, box, word(moov, box) + size);
        moov.insert(moov.begin() + insert, size, 0);
        put(moov, insert, size);
        std::memcpy(moov.data() + insert + 4, "ctts", 4);
        put(moov, insert + 12, offsets.size());
        for (size_t i = 0; i < offsets.size(); ++i) {
            put(moov, insert + 16 + i * 8, 1);
            put(moov, insert + 20 + i * 8, offsets[i] + shift);
        }
    }
    if (pwrite(fd, moov.data(), moov.size(), pos) != static_cast<ssize_t>(moov.size()))
        throw std::runtime_error("写入 MP4 时间表失败");
}

void copyTrack(OH_AVDemuxer *demux, int track, OH_AVMuxer *mux, int dest, OH_AVBuffer *buffer,
               std::vector<int64_t> *pts = nullptr)
{
    int64_t firstDts = 0;
    int count = 0;
    while (read(demux, track, buffer)) {
        if (pts) {
            auto params = own<OH_AVFormat_Destroy>(OH_AVBuffer_GetParameter(buffer));
            auto attr = attributes(buffer);
            int64_t dts = attr.pts;
            OH_AVFormat_GetLongValue(params.get(), OH_MD_KEY_DECODING_TIMESTAMP, &dts);
            if (!count) firstDts = dts;
            pts->push_back(attr.pts);
            attr.pts = dts - firstDts;
            check(OH_AVBuffer_SetBufferAttr(buffer, &attr), "设置解码时间失败");
        }
        check(OH_AVMuxer_WriteSampleBuffer(mux, dest, buffer), "写入 MP4 样本失败");
        ++count;
    }
    if (!count) throw std::runtime_error("媒体轨道为空");
}
} // namespace

MovingPhotoVideoProbe prepare_moving_photo_video(const std::string &input, const std::string &output)
{
    File in(input, O_RDONLY);
    auto source = own<OH_AVSource_Destroy>(OH_AVSource_CreateWithFD(in.fd, 0, lseek(in.fd, 0, SEEK_END)));
    auto info = own<OH_AVFormat_Destroy>(OH_AVSource_GetSourceFormat(source.get()));
    int64_t duration = 0;
    if (!OH_AVFormat_GetLongValue(info.get(), OH_MD_KEY_DURATION, &duration) || duration <= 0)
        throw std::runtime_error("无法读取视频时长");
    MovingPhotoVideoProbe probe;
    probe.durationMs = (duration + 999) / 1000;
    if (duration > 10000000) return probe;

    int tracks = getInt(info.get(), OH_MD_KEY_TRACK_COUNT);
    int video = -1, audio = -1;
    std::string audioMime;
    for (int i = 0; i < tracks; ++i) {
        auto fmt = own<OH_AVFormat_Destroy>(OH_AVSource_GetTrackFormat(source.get(), i));
        const char *mime = nullptr;
        if (!OH_AVFormat_GetStringValue(fmt.get(), OH_MD_KEY_CODEC_MIME, &mime)) continue;
        std::string type(mime);
        if (getInt(fmt.get(), OH_MD_KEY_TRACK_TYPE) == MEDIA_TYPE_VID &&
            (type == OH_AVCODEC_MIMETYPE_VIDEO_HEVC || type == OH_AVCODEC_MIMETYPE_VIDEO_AVC)) {
            int w = getInt(fmt.get(), OH_MD_KEY_WIDTH), h = getInt(fmt.get(), OH_MD_KEY_HEIGHT);
            if (w * h > probe.width * probe.height) {
                video = i;
                probe.width = w;
                probe.height = h;
                probe.mime = type;
            }
        } else if (audio < 0 && type.find("audio/") == 0) {
            audio = i;
            audioMime = type;
        }
    }
    if (video < 0) throw std::runtime_error("未找到 HEVC 或 AVC 主视频轨");
    probe.hasAudio = audioMime == OH_AVCODEC_MIMETYPE_AUDIO_AAC;
    char brand[12]{};
    if (input.size() >= 4 && !strcasecmp(input.c_str() + input.size() - 4, ".mp4") &&
        pread(in.fd, brand, sizeof(brand), 0) == sizeof(brand) && !memcmp(brand + 4, "ftyp", 4) &&
        memcmp(brand + 8, "qt  ", 4) && tracks == 1 + int(probe.hasAudio)) return probe;

    // Reading one track to EOS can discard queued samples from the other on Media Kit.
    auto videoReader = own<OH_AVDemuxer_Destroy>(OH_AVDemuxer_CreateWithSource(source.get()));
    auto vf = own<OH_AVFormat_Destroy>(OH_AVSource_GetTrackFormat(source.get(), video));
    auto scratch = own<OH_AVBuffer_Destroy>(OH_AVBuffer_Create(std::max(4 << 20, getInt(vf.get(), OH_MD_KEY_MAX_INPUT_SIZE))));
    File out(output, O_CREAT | O_EXCL | O_RDWR);
    try {
        auto mux = own<OH_AVMuxer_Destroy>(OH_AVMuxer_Create(out.fd, AV_OUTPUT_FORMAT_MPEG_4));
        int v = -1, a = -1;
        check(OH_AVMuxer_AddTrack(mux.get(), &v, vf.get()), "添加视频轨失败");
        check(OH_AVMuxer_SetRotation(mux.get(), getInt(vf.get(), OH_MD_KEY_ROTATION)), "设置视频旋转失败");
        check(OH_AVDemuxer_SelectTrackByID(videoReader.get(), video), "选择主视频轨失败");
        std::vector<Packet> packets;
        if (audio >= 0) {
            auto audioSource = own<OH_AVSource_Destroy>(OH_AVSource_CreateWithFD(in.fd, 0, lseek(in.fd, 0, SEEK_END)));
            auto demux = own<OH_AVDemuxer_Destroy>(OH_AVDemuxer_CreateWithSource(audioSource.get()));
            auto af = own<OH_AVFormat_Destroy>(OH_AVSource_GetTrackFormat(source.get(), audio));
            check(OH_AVDemuxer_SelectTrackByID(demux.get(), audio), "选择音轨失败");
            if (!probe.hasAudio) {
                try {
                    if (audioMime != OH_AVCODEC_MIMETYPE_AUDIO_RAW) throw std::runtime_error("不支持此音轨");
                    auto aac = own<OH_AVFormat_Destroy>(OH_AVFormat_CreateAudioFormat(
                        OH_AVCODEC_MIMETYPE_AUDIO_AAC, 48000, getInt(af.get(), OH_MD_KEY_AUD_CHANNEL_COUNT)));
                    packets = encodePcm(demux.get(), audio, af.get(), aac.get(), scratch.get());
                    af = std::move(aac);
                    probe.hasAudio = true;
                } catch (const std::runtime_error &e) {
                    probe.warning = std::string(e.what()) + "，将保存静音动态照片";
                }
            }
            if (probe.hasAudio) check(OH_AVMuxer_AddTrack(mux.get(), &a, af.get()), "添加音轨失败");
            check(OH_AVMuxer_Start(mux.get()), "启动 MP4 封装失败");
            if (probe.hasAudio && packets.empty()) copyTrack(demux.get(), audio, mux.get(), a, scratch.get());
        } else {
            check(OH_AVMuxer_Start(mux.get()), "启动 MP4 封装失败");
        }
        for (const auto &packet : packets) {
            OH_AVCodecBufferAttr attr{packet.pts, static_cast<int>(packet.bytes.size()), 0, 0};
            std::memcpy(OH_AVBuffer_GetAddr(scratch.get()), packet.bytes.data(), packet.bytes.size());
            check(OH_AVBuffer_SetBufferAttr(scratch.get(), &attr), "设置 AAC 帧失败");
            check(OH_AVMuxer_WriteSampleBuffer(mux.get(), a, scratch.get()), "写入 AAC 帧失败");
        }
        std::vector<int64_t> pts;
        copyTrack(videoReader.get(), video, mux.get(), v, scratch.get(), &pts);
        check(OH_AVMuxer_Stop(mux.get()), "完成 MP4 封装失败");
        mux.reset();
        restorePresentation(out.fd, pts, cleanAperture(in.fd, probe.width, probe.height));
        probe.remuxed = true;
        return probe;
    } catch (...) {
        unlink(output.c_str());
        throw;
    }
}
