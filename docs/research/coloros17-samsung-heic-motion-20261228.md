# ColorOS 17 相册读取三星 HEIC 动态照片

2026-12-28 · OPPO Find X8 Ultra（PKJ110）· ColorOS 17.0.2.300 · 相册 `com.coloros.gallery3d` 17.31.17（17031017）

这版相册能显示三星 HEIC 的 ProXDR 静帧，但实况读取器在解析 XMP 前就要求 JPEG 文件头。换目标相册、调整封面时间或保留三星私有尾部都无法改变这个入口条件。将两份原片的静帧转为双层 HDR JPEG 并接回原视频后，X8U 相册都能显示 ProXDR、长按播放、松开恢复 HDR。

## 识别条件

[系统相册实测](../validation/v1.5.0-x8u.md#android-动态照片)中，第一组原片和沿用格式的 HEIC 成品长按 4.1 秒均保持静止，JPEG 95 成品能播放同一段视频。三者在 MediaStore 的 `o_is_live_photo` 都是 0。仅靠这个字段会漏掉可播放的照片。

在 X8U 上用独立进程加载实装相册的 `OLiveDecodeImpl` 1.1.8，以文件副本逐份调用相册使用的解码入口。该版本的调用顺序为 `pkz.i()` → `got.b()` → `mot.a()`，对应实况解码器、`JpegOLiveReader` 和 `JpegSectionParser`。最后一步读取开头的 `FF D8`，通过后才从 APP1 读取动态照片 XMP。

两组 [Galaxy S26 Ultra 原片](https://github.com/21Z121Z1/XDRemux/tree/634f10667511645e434fc0eb3c9e1e3f370fa239/fixtures/motion-photo/samsung)分别为 `heif-ultrahdr-01.heic` 和 `heif-ultrahdr-02.heic`。全部副本以 `_MP` 结尾并保留实际容器扩展名。表中数值为相册解码器返回的视频起点，单位字节。

| 样片 | 原片 HEIC | 通用 HEIC | 现有 SDR JPEG 95 | 实验 HDR JPEG 95 | 主视频字节 | 封面时间 µs |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| 01 | 拒绝文件头 | 拒绝文件头 | 2,800,017 | 2,866,589 | 3,949,505 | 1,540,401 |
| 02 | 拒绝文件头 | 拒绝文件头 | 2,777,170 | 2,842,590 | 4,369,778 | 2,518,658 |

四份 HEIC 都以 `00 00 00 1C 66 74 79 70` 开头，日志为 `JpegSectionParser, [parse] not valid jpeg file`。四份 JPEG 的返回范围和时间均与原片主视频匹配。另用三星 JPEG 原片和 OPPO 双流 JPEG 原片各自的通用 HDR JPEG 成品交叉验证，二者也能读出视频。

## HEIC 封装

[Android Motion Photo 1.0](https://developer.android.com/media/platform/motion-photo-format) 允许 HEIC，要求主图目录的 `Padding` 为 8，视频放在末尾的 `mpvd` 中。两组原片在 `mpvd` 之后还带有 605,040 和 475,743 字节的 `sefd`，其中含三星自动播放副流。原片目录的视频长度包含这段尾部。

[正式导出](../../xdremux/rust/src/motion_photo_export/android.rs)省略私有尾部，保留主视频、封面时间和静帧 HDR。两份成品的 `mpvd` 均位于文件末尾，盒长等于视频长度加 8，目录中的视频长度等于主视频长度。每组选择三星、OPPO 或 Android 通用并沿用 HEIC 时，三份输出逐字节相同。各容器的主视频都与对应原片逐字节相同，分别为 92 和 100 帧 HEVC，含 AAC 音频。

## 双层 HDR JPEG 对照

复用[双层 JPEG 编码](../../xdremux/rust/src/jpeg_export_heif.rs)和[动态照片目录](../../xdremux/rust/src/motion_photo_export.rs)，以质量 95 写入主图、ISO 21496-1 增益图，再接原始 MP4。封面时间沿用原片 XMP。两组的主图均与现有质量 95 的 SDR JPEG 解码结果逐像素相同，ICC 配置也相同。

| 样片 | SDR JPEG 字节 | HDR JPEG 字节 | 增量字节 | 增益图字节 | 增益图平均绝对误差 | P99 | 最大误差 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 01 | 6,749,522 | 6,816,094 | 66,572 | 66,320 | 0.151 | 2 | 8 |
| 02 | 7,146,948 | 7,212,368 | 65,420 | 65,168 | 0.147 | 2 | 9 |

按原图方向旋转 HEIC 的增益图后，与 JPEG 解码出的三通道增益图逐通道比较，范围 0–255。X8U 的 `BitmapFactory` 从两份实验输出均读出 3000 × 4000 Display P3 主图、750 × 1000 增益图和 1.0–4.92458 的显示比范围，与原片的 2.3 EV 上限一致。现有 SDR JPEG 的 `hasGainmap()` 为假。

## X8U 相册长按播放

在系统相册通过 MediaStore 打开各份样片，长按 4.1 秒，取屏幕中部 6 帧，与按下前的封面比较。下表为 8 位 RGB 通道平均绝对差的最大值。松开后约 1.2 秒再次取样，五份样片的取样区域均与起始封面逐像素相同。

| 样片 | 相册标识 | 长按画面差值峰值 | 播放 |
| --- | --- | ---: | --- |
| 01 实验 HDR JPEG | 实况、ProXDR | 52.88 | 可播放 |
| 02 实验 HDR JPEG | 实况、ProXDR | 73.39 | 可播放 |
| 02 HEIC 原片 | ProXDR | 0 | 静止 |
| 02 通用 HEIC | ProXDR | 0 | 静止 |
| 02 现有 SDR JPEG | 实况 | 64.61 | 可播放 |

单独记录 SurfaceFlinger 报告的显示亮度与 SDR 白点之比。两张 HDR JPEG 的封面均为 4.925，播放原始 BT.709 SDR 视频时降至 1.0。以长按命令结束为起点，约 1.28 秒、1.20 秒后首次采到 4.925。两次各有 43 和 42 个亮度样本。02 的 SDR JPEG 对照共 44 个样本，全程为 1.0。

## 适用范围

- 本文的 SDR JPEG 对照来自 52 版。[53 版导出](../validation/v1.5.0-b11-android-motion.md#双层-hdr-jpeg)按原片是否有可用增益图区分双层 HDR 和单层 SDR，重编码前均需确认。
- 结论限于这版 ColorOS 相册和两组样片。系统亮度比只反映 HDR 余量。原片视频仍为 SDR，三星 One UI 相册需三星设备验证。
- ExifTool 13.68 对两份实验输出及两份厂商 JPEG 对照的 `Google:GainMapImage` 返回了 MP4。核对增益图应使用 MPF 的 `MPImage2`，其字节与核心解析结果一致。
