# Android HDR 兼容性探针

在 Android 设备上询问系统框架，它如何读取每张 HDR 图片。它不使用本项目的解码代码，结果可以回答两个问题：设备能否解码这张照片，系统能否识别它的增益映射。

## 用法

```sh
python3 tools/android/hdr_probe.py --samples a.heic b.heic --out report.md --json report.json
```

脚本会编译并签名探针 APK、安装到设备、推送样本、运行并汇总报告。连接多台设备时用 `--serial` 指定一台，SDK 不在默认位置时用 `--sdk` 指定。

没有设备时可以只检查探针能否构建：

```sh
python3 tools/android/hdr_probe.py --build-only
```

需要 JDK、Android SDK 的 build-tools 与 platform-tools。设备需开启 USB 调试。

## 每张照片记录的内容

| 视角 | 来源 | 内容 |
|---|---|---|
| 容器 | `MediaExtractor` | 轨道的 MIME、编码尺寸、旋转、颜色标准、传递函数、范围、HDR 静态信息 |
| Exif | `android.media.ExifInterface` | 方向、品牌、像素尺寸 |
| 解码 | `ImageDecoder` | 解码尺寸、颜色空间、位图配置、平均 RGB |
| 增益映射 | `Bitmap.getGainmap()` | 是否存在、尺寸、满 HDR 显示比例、epsilon 参数 |

## 报告

`--out` 写出 Markdown 报告，默认打印到标准输出。每张照片的判定有五种：

- **识别增益映射**：系统解码了照片并交出增益映射。
- **可解码，无增益映射**：系统解码了照片，但没有增益映射。
- **可解码，增益映射未知**：设备低于 Android 14，系统接口不提供增益映射。
- **无法解码**：`ImageDecoder` 解码失败，明细里附系统给出的原因。
- **失败**：探针无法读取该文件。

建议同时推送同一张照片的原片与成品。两者在设备上的判定、解码尺寸和 Exif 方向应当一致。
