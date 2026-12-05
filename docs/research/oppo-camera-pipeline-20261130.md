# OPPO 相机拍照流程逆向（2026-11-30）

> 问题：ColorOS 17.0.1.201 / PKJ110 固件里，一次拍照从快门到文件落盘的完整链路是什么；私有尾部各条目由谁生成、与 [oppo-proxdr.md](../formats/oppo-proxdr.md) 的结论如何对应。
> 样本：`PKJ110_17.0.1.201(CN01)_PKJ110_11.F.30_2300_202611110048.zip`（9,975,159,312 字节，Android 17 / ColorOS 17.0.0 / 项目号 24019）；`OplusCamera.apk` 7.006.317（SHA-256 `8ba4837a11d7ad0255b2cd0a0584ecb435f9f96a6fd478a22308caa4051c6c2f`）。
> 结论状态：架构与关键交接点为 **已实测**（固件提取 + 真机样张双向对上）；相机为何不用标准 tmap、gain map 数值域等为 **未验证**（§9）。
> 方法：静态阅读固件与 APK（jadx / apktool / nm / strings），没有运行相机；真机样张只用于尾部字节核对。
> 关联：[oppo-proxdr.md](../formats/oppo-proxdr.md)（尾部与 LHDR/UHDR）、[oppo-gallery-17.24.12-20261114.md](oppo-gallery-17.24.12-20261114.md)（图库侧对照）、[oppo-proxdr-families.md](oppo-proxdr-families.md)（样张家族）、[oppo_payload_extract.py](../../tools/research/oppo_payload_extract.py)（提取工具）。

---

## 0. 一页结论

1. **OPPO 的「拍照流程」是三层拼起来的**：应用（`com.oplus.camera`）负责模式/UI/设置/落盘；高通 camx/CHI + OPPO 自己的 CHI 节点与 3A 负责取帧与 ISP；OPPO 的 **APS**（`odm/lib64/libAlgoProcess.so` + `libAlgoInterface.so`）负责多帧合成、HDR/夜景、BasicTone 调色、增益映射与编码——**增益映射不是应用算的，是 vendor 侧 APS 算完回传给应用的**。
2. **相机私有元数据是一套 600+ 键的 vendor tag 体系**（`com.oplus.*`），应用通过 `com.oplus.hardware.camera2.OplusCaptureResult` + `CameraMetadataNative` 指针直接读全部键；OCS SDK（`com.oplus.ocs`）在其上封装了「打开相机 / 配置 / 预览 / 拍照 / 延迟任务」。
3. **HDR 有三条并行路径**：ArcSoft **TurboHDR**（RAW 多帧，`libarcsoft_turbo_hdr_raw.so`）、**LocalHDR**（本地区域色调 + `linear.mask` + 144 B meta）、**JpegR/UltraHDR**（dlopen `libapsultrahdr.so`，即 Google libultrahdr，生成 ISO 风格增益映射 JPEG）。
4. **SDR 基准（BasicTone）是 GPU 上的 3D LUT 管线**：LMT（64³）→ SC（16³/32³ 饱和/对比）→ CMCW（16³/32³ 色温色调）→ ODT（64³ 显示变换）→ 暗角表（13×17）+ 抖动；LUT 与暗角表**随照片写进文件尾部**（`basictone.lmtlut.table` / `basictone.vig.table`）。
5. **私有尾部由应用侧写**：`libgallery_fileextender.so`（`Container_*` / `Writer_*`），JSON manifest + footer（`NUL + tag + u32 长度`），tag 就是 `Storage` 里 `setTag("wtmk")` / `setTag("jxrs")`。真机样张实测 footer 为 `\0jxrs`，与固件代码一致。
6. **相机 HEIC 走 `OplusHeifWriter`**（MediaCodec `c2.qti.hevc.encoder` + 自研 muxer + XMP 注入 + `addGainMap`/`addMotionPhoto`/`createLivePhoto`），这条路径里**没有** `tmap` / ISO 21496 字样，HDR 仍靠私有尾部；但系统里另有一套**支持 ISO 21496-1 的 10-bit HEIF 栈**（`liboplus_10bitHeif.so` 12 MB，Rust 实现，含 `tmap`/`GainMap`/`hdrgm`/`urn:iso:std:iso:ts:21496:-1`），由 `OplusImageHdrImpl`（`com.oplus.media`）驱动——**相机是否/何时走这套尚未验证**（见 §9）。
7. **「即拍即走」靠 defer 机制**：`ro.oplus.camera.defercap.support=1`、`OffScreenDeferJobService`、`CameraUnitClient.executeDeferJob`、`com.oplus.quick.jpeg*` 键——先回一张 quick JPEG，重处理在离屏/前台服务里完成。
8. **X8U 的模组**：主摄 8.67 mm f/1.8 1.60 µm、超广 2.31 mm f/2.05 0.64 µm、3× 长焦 16.53 mm f/2.10 2.00 µm、6× 超长焦 24.85 mm f/3.20 0.80 µm，另有**多光谱传感器**（`zfmultispectral`）参与色彩；支持 4 摄 SAT 融合（`4SatR`）与 8192×6144 RAW。

---

## 1. 固件与方法

### 1.1 OTA 包结构

`unzip -l` 只有 5 个文件，实质是 A/B 全量包：

| 文件 | 大小 | 说明 |
|---|---|---|
| `payload.bin` | 9,975,159,312 B | update_engine payload |
| `payload_properties.txt` | 429 B | `METADATA_SIZE=361375`、`FILE_HASH`、`security_patch=2026-11-01` |
| `care_map.pb` / `META-INF/*` | — | A/B 元数据 |

### 1.2 payload 的两个非标准点（复现时必须知道）

- **manifest 字段号与 AOSP `update_metadata.proto` 不一致**：分区数组在 **field 13**（不是 2），`PartitionUpdate` 里 `new_partition_info` 在 **7**、`operations` 在 **8**；`InstallOperation` 仍是 AOSP 排布（`type=1, data_offset=2, data_length=3, dst_extents=6, data_sha256_hash=8`）。逐字段解码实测得出，未依赖任何 OPPO 私有的 proto 文件。
- **数据区起点比 manifest 末尾晚 267 字节**：`24 + 361351 + 267 = 361642`。第 0 字节起是一个 protobuf 头（`0a 88 02 12 80 02 <256B>`），跳过 267 字节后第一个 op 的 xz 流能精确解到 2 MiB（`eof=True, unused=0`）。按 `data_offset` 直接读会得到「能解压但内容是垃圾」的假象——这是本轮踩到的第一个坑。

### 1.3 分区与文件系统

所有业务分区都是 **EROFS**（superblock magic `0xE0F5E1E2`，偏移 1024），不是 ext4；`fsck.erofs --extract=` 可直接整分区解出（`lz4/lzma/deflate` 三种压缩都支持）。

| 分区 | 声明大小 | 与相机的关系 |
|---|---|---|
| `system` | 1001 MiB | 框架、`CameraExtensionsProxy` |
| `system_ext` | 889 MiB | `liboplusheifwriter.so`、`liboplus_heifconverter.so` |
| `product` | 161 MiB | 少量权限/overlay |
| `vendor` | 621 MiB | Qualcomm camx/CHI、`camera.qcom.sm8750.so`、sensor/eeprom 驱动 |
| `odm` | 3212 MiB | **OPPO 相机配置（2.5 GB）**、`libAlgoProcess`、`libAlgoInterface`、CHI 节点 |
| `my_product` | 1450 MiB | **OplusCamera.apk** |
| `my_stock` | 4520 MiB | OPPO 应用（图库 `OppoGallery2` 等） |
| 其余 | ~1.3 GiB | modem/dtbo/boot 等 |

> 复现脚本：`tools/research/oppo_payload_extract.py`（解析 manifest，多线程解 xz 落 sparse 镜像）。

### 1.4 分析方法

- **Java/Kotlin**：`jadx -d ... --no-res --no-imports`（9,004 个 `com.*` 类，138 个反编译失败类不影响主线）。
- **资源/Manifest**：`apktool d -s`（拿到 `android:process`、service 列表、版本号）。
- **原生库**：`nm -DC --defined-only`（C++ 符号未剥离）+ `strings`（dump 名、日志、错误串）。
- **交叉验证**：把固件里的 entry 名/尺寸与本机语料 `test-media/sources/oppo-camera-heic/` 的真机样张尾部逐条对齐（见 §7.4；样张按 `fixtures/README.md` 政策不入库），这是最硬的一环。

---

## 2. 相机硬件与模组

`odm/etc/camera/CameraHWConfiguration.config`（ASCII，274,161 B）给出 `Project=24019`、`NumLogicalCameras=7`：

```
SensorNameList = zfmain; zffront; zfultrawide2; zftele2; zfultratele2;
                 zfultrawide; zftele; zfultratele; zfmultispectral
CameraTypeList = 0; 1; 2; 6; 26; 2; 6; 26; 20
```

| 传感器 | 类型 | 物理焦距（EDOFParm efl） | 光圈 | 像素尺寸 | 说明 |
|---|---|---|---|---|---|
| `zfmain` | 0 | 8.67 mm | f/1.8 | 1.60 µm | 主摄，1 英寸级，50 MP |
| `zfultrawide` / `zfultrawide2` | 2 | 2.31 mm | f/2.05 | 0.64 µm | 超广（L/S 两套标定），50 MP |
| `zftele` / `zftele2` | 6 | 16.53 mm | f/2.10 | 2.00 µm | 长焦（产品口径 3×） |
| `zfultratele` / `zfultratele2` | 26 | 24.85 mm | f/3.20 | 0.80 µm | 潜望超长焦（产品口径 6×） |
| `zffront` | 1 | — | — | — | 前摄 |
| `zfmultispectral` | 20 | — | — | — | **多光谱**（`SFSpectralSensorAssistV1`、`aecxspectralsensor`） |

数据源：`[EDOFParm]`（`Parm[zfmain] = 8.67;1.80;1.60;15;5.0` 依次为 efl / fno / pixel_size / min_FD / ratio）。**固件只给物理焦距**，等效焦距需靶面尺寸，本轮不逐项折算（主摄按 13.1 mm 靶面宽估算约 23 mm，其余仅列产品口径）。表中「1 英寸级」「3×/6×」为产品规格/推断，非固件字面值。RAW 最大 `8192×6144`；JPEG 默认 `4096×3072`，`80ac` 模式可到 `8000×3636`。

同一份配置还写死了能力面：`IsTurboRawFeatureTypeList=48;49;50;51`、`IsZslBracketModeList=0;34;36`、`Is2DolFeatureTypeList=50;61;62;66;73;74;77;78;79`、`EnableOfflineFeatureList=0x8001;0x8011;…`。这些 op-mode 编号就是 §4.2 里 `ConfigureKey` 的 `operation_mode` 取值域。

其它相机相关服务/库（`odm/lib64`）：`vendor.oplus.hardware.camera.aon`（AON 常开相机）、`camera_rfi`（射频干扰检测）、`cammidasservice`（Midas 标定）、`vendor.oplus.hardware.extcamera`（外接相机）。

---

## 3. 分层架构（一次按下快门，谁在干什么）

```
┌── L1 应用：com.oplus.camera 7.006.317（my_product/app/OplusCamera）
│    模式模块 feature/{photo,night,portrait,highresolution,street,xpan,livephoto,…}
│    ApsService(前台服务) · OffScreenDeferJobService · TuningParameterUpgradeService
│    Storage.O(CameraPicture) → OplusFileExtenderHelper（写尾部）
│    ↑ 回调：CameraPictureCallback（主图 + 扩展数据）
│
├── L2 相机 SDK / 框架：com.oplus.ocs + android.hardware.camera2
│    CameraUnitClient.openCamera / addDeferJobParam / executeDeferJob
│    PreviewKey / ConfigureKey / CaptureResultKey（613 个 com.oplus.* 键）
│    OplusCaptureResult + CameraMetadataNative（按指针枚举全部 vendor tag）
│
├── L3 vendor 相机栈（cameraserver 内的 provider）
│    vendor/lib64/hw/camera.qcom.sm8750.so → camx + CHI(Feature2)
│    QTI 节点（IFE/BPS/JPEG/…） + OPPO 节点（odm/lib64/camera/components/com.oplus.node.*）
│    OPPO 3A：libcam.oplus.3a.v3.so（AEWrapV3 / AFWrapV3 / AWBWrapV3 / PDWrapV3）
│
├── L4 快照算法 APS（odm/lib64）
│    libAlgoProcess.so（7.2 MB，调度/管线/编码）
│    libAlgoInterface.so（60 MB，算法实现 + ArcSoft 静态库）
│    libarcsoft_turbo_hdr_raw.so / libarcsoft_tfm.so / libBasicTonePhoto.so /
│    libapsultrahdr.so / libapsjpeg.so / libapsexif.so / libapsdngsdk.so / libOPAlgoCam*.so
│
└── L5 容器与落盘
     system_ext/lib64/liboplusheifwriter.so（HEIC：HEVC + muxer + XMP + addGainMap）
     my_product/.../libgallery_fileextender.so（尾部：JSON manifest + footer）
     system_ext/lib64/liboplus_heifconverter.so（HEIC→JPEG）
```

---

## 4. 应用层（`com.oplus.camera`）

### 4.1 规模与模式

- `OplusCamera.apk` 171.7 MB、35 个 `classesN.dex`（`classes.dex` + `classes2..35.dex`）、`com.*` 下 9,004 个类；`lib/arm64-v8a/` 36 个 `.so`（含水印 `libwatermark_photo.so`、`libWaterMark-Jni.so`，EXIF `libexif-jpeg-aps.so`、`libJniMetaTransform.so`，图库 olive 解码器 `com.oplus.gallery.olive_decoder.*`）。
- 模式目录（`feature/`）实测存在：`night`、`nightpro`、`highresolution`、`superhighpixel`、`street`、`xpan`、`longexposure`、`livephoto`、`video`、`video_livephoto`、`blur`（人像）、`microscope`、`panorama`、`timelapse`、`tiltshift`、`under_water`、`retrocamera`、`idphoto`、`supertext`/`supertexttwo`、`aiscenery`、`aicomposition`、`aiMasterWatermark` 等。
- 主模式下发尺寸 `4096×3072`；`80ac` 走 `8000×3636`（`CameraHWConfiguration.config` 的 `OemSupportedCustomInfoSizes*`）。

### 4.2 私有元数据：613 个 `com.oplus.*` 键

`com/oplus/ocs/camera/CameraParameter.java` 一个文件里就有 **613** 个 `com.oplus.*` 键，分三类：

| 类型 | 作用 | 例子 |
|---|---|---|
| `ConfigureKey` | 开流前配置（会话级） | `com.oplus.camera.capture.mode`、`com.oplus.configure.raw.control` |
| `PreviewKey` | 预览态可动态改 | `com.oplus.camera.face.beauty.enable`、`com.oplus.blur.level`、`com.oplus.camera.filter.intensity` |
| `CaptureResultKey` | 拍照结果回传（含扩展数据） | `com.oplus.gain.map`、`com.oplus.linear.mask`、`com.oplus.basictone.info`、`com.oplus.watermark` |

拍照结果的「扩展数据」就是尾部条目的来源，键名与尾部名字一一对应（`com.oplus.local.hdr` ↔ `local.hdr.meta.data` 等），完整映射见证据文档。

### 4.3 OCS SDK：应用与相机引擎的契约

`com.oplus.ocs.camera.CameraUnitClient`（495 行，方法面很小但很关键）：

```java
openCamera(String, CameraStateCallback, Handler)                 // 打开
setPreCaptureParams(Bundle)                                      // 拍照前置参数
addDeferJobParam(ImageReader, Image, CaptureResult, Map)         // 把一帧 raw/jpeg 交给「延迟任务」
addDeferJobParam(ImageReader, Image, Map)
executeDeferJob(int, Map<String,String>)                         // 触发离屏重处理
registerCaptureDeferPictureCallback(CameraPictureCallback, Handler)
getCameraIdTypeMap() / getAllSupportCameraMode() / hasFeature(String)
```

`CameraUnitClient.addDeferJobParam` 直接吃 `android.media.ImageReader` / `Image` / `CaptureResult`——说明**应用自己持有一部分 camera2 输出面**，OCS/APS 负责后续处理与编码，而不是完全黑盒。

### 4.4 读全部 vendor tag 的捷径

`com/oplus/compat/hardware/camera2/impl/CameraMetadataNativeNative`：

```java
getMetadataPtr(CameraMetadata)                       // 拿 native 指针
getVendorTagId(CaptureResult)                        // 枚举全部 key → tag id
```

配合 `com.oplus.hardware.camera2.OplusCaptureResult`，应用能读到 HAL 暴露的任意私有键，不需要 `CameraCharacteristics.getAvailableCaptureRequestKeys()` 白名单——这就是 600+ 私有键能落地的机制。

### 4.5 关键服务（`AndroidManifest.xml`）

| 服务 | 作用 |
|---|---|
| `aps.service.ApsService` | **前台服务**，持有 `CameraPictureCallback`，拍照结果与后处理在 Activity 之外完成（后台/离屏也能拍完） |
| `feature.defer.js.OffScreenDeferJobService` | JobService，离屏继续跑 defer 任务 |
| `upgrade.tunning.TuningParameterUpgradeService` | **调参包在线升级**（`TuningParameter`），对应 `odm/24019_*_param_bins_force-timestamp` 标记文件 |
| `feature.aiMasterWatermark.GalleryConnectionService` | 与图库连接，同步 ProXDR 开关状态（`pro_xdr_state` / `PRO_XDR_STATE_KEY`） |
| `remote.RemoteService`、`keymagic.KeyMagicService`、`bluetooth.BlueToothScanService`、`migration.CameraBRPluginService` | 远控/键控/蓝牙/迁移 |

另有系统应用 `system/system/app/CameraExtensionsProxy`：Android **CameraX/Camera2 extensions** 的 vendor 实现（`HdrImageCaptureExtenderImpl`、`BokehImageCaptureExtenderImpl`、preview stabilization），给第三方 App 用。

### 4.6 一次拍照的时序（应用视角）

1. 预览：`CameraUnitClient` 建会话，`PreviewKey` 下发（HDR 预览开关、美颜、滤镜、变焦）。
2. 按下快门：`setPreCaptureParams` → 触发 capture（`com.oplus.camera.capture_job_type`、`capture_mode` 等键）。
3. HAL 侧多帧采集 → APS 合成 → 返回 `CameraPictureResult`：
   - 主图（JPEG 或 HEIF）
   - `com.oplus.gain.map` / `com.oplus.uhdr.gainmap.info`
   - `com.oplus.linear.mask` / `com.oplus.local.hdr` / `com.oplus.hdr.transform.data`
   - `com.oplus.basictone.info` / `basictone.vig.table.data` / `basictone.tune.lut.table.data`
   - 水印、深度、人像 mask/mesh、滤镜、大师预设等
4. `ApsService` 收到回调 → `Storage.O(CameraPicture)` 打包尾部 → 插入 MediaStore。
5. 若开了 defer：先落 quick JPEG（`com.oplus.quick.jpeg`），全质量结果由 `executeDeferJob` / `OffScreenDeferJobService` 完成后**替换**（`defer.picture.format`、`capture_200m_defer_job_type`）。

---

## 5. 框架与 HAL 层

### 5.1 高通侧

- `vendor/lib64/hw/camera.qcom.sm8750.so`（SM8750 = 骁龙 8 至尊版）+ `com.qti.chi.override.so` + `libchifeature2.so`：标准 **camx + CHI Feature2**。
- 每个模组一个 sensor 库：`odm/lib64/camera/com.qti.sensor.zf{main,tele,ultratele,ultrawide,front,multispectral}.so`，配套 `com.qti.sensormodule.*.bin`、`com.qti.tuned.*.bin`（主摄 13.2 MB、超长焦 16.1 MB）、`eeprom_zf*_eeprom.bin`、`libae/af/awb/pd CustomParam_Cam*.bin`、`awb_parameter_zf*.bin`（主摄 28.5 MB）。

### 5.2 OPPO 的 CHI 节点（`odm/lib64/camera/components/`）

| 节点 | 推断职责（依据符号/字符串） |
|---|---|
| `com.oplus.node.sstabphoto.so` | 拍照静态稳像/SAT 拍照支路（`2sat Tele case`、`keyFrontCount`） |
| `com.oplus.node.sstabdefer.so` / `sstabrealt.so` | 延迟拍照、实时稳像 |
| `com.oplus.node.mvgsat.so` | **MVG SAT**（多摄视差融合，`CHISAT`、`SAT output pixel shift`） |
| `com.oplus.node.videoltm.so` | 视频局部色调映射（`CHIVIDEOLTM`、`AutoHDROnly`） |
| `com.oplus.node.videoainr.so` | 视频 AI 降噪 |
| `com.oplus.node.depth.so` / `evaof.so` / `preview.so` | 深度、EVAOF（对焦辅助）、预览 |
| `com.oplus.stats.aec/af/awb/pdlib.so` | OPPO 3A 统计量注入 |

`libcam.oplus.3a.v3.so` 导出 `AEWrapV3/AFWrapV3/AWBWrapV3/PDWrapV3::getInstance`——即 OPPO 侧 3A 的 V3 包装层，挂在 CHI 统计节点上；`libcam.oplus.3a.v2.so` 为旧版兼容。

---

## 6. 快照算法：APS（`odm/lib64`）

### 6.1 组件

| 库 | 大小 | 职责 |
|---|---|---|
| `libAlgoProcess.so` | 7.2 MB | 快照调度、管线、格式转换、编码、dump |
| `libAlgoInterface.so` | 60 MB | 算法接口 + 静态链接的 ArcSoft/自研实现 |
| `libarcsoft_turbo_hdr_raw.so` / `libarcsoft_tfm.so` | — | **ArcSoft TurboHDR（RAW 多帧）/ TFM** |
| `libBasicTonePhoto.so` | 538 KB | GPU（GLES）3D LUT 调色 + 暗角 + 抖动 |
| `libapsultrahdr.so` | 450 KB | **Google libultrahdr**（`uhdr_*` API），JpegR 增益映射 |
| `libapsjpeg.so` / `libapsexif.so` | — | JPEG 编解码 / EXIF（MakerNote 保留） |
| `libapsdngsdk.so` / `libdngsdkwrapper.so` | — | Adobe DNG SDK（Pro RAW） |
| `libOPAlgoCam*.so` | — | HDRTransform(Camera/Quick/Portrait)、HybridRaw、人像、美颜、分割 |
| `libOplusPDCore.so` / `libopluspdparam.so` | — | PD（相位对焦）核心与参数 |

### 6.2 关键符号（`nm -DC`，未剥离）

```
android::APSUltraHdr::generateGainMap(AlgoProcessData*)
android::APSUltraHdr::generateUltraHDRGainMap(ApsBufferPlanes&, ApsBufferPlanes&, buffer_info_t*, GainmapMetadata*)
android::APSUltraHdr::applyGainmap(ApsBufferPlanes&, buffer_info_t const&, GainmapMetadata*, void*)
android::APSUltraHdr::jpegrCodec(AlgoProcessData*, void*, buffer_info_t&, APSData&)
android::APSUltraHdr::jpegrSrcCodec / waterMarkSrcJpegrCodec
android::APSUltraHdr::edrScaleCalculator(LocalHDRData*)
android::APSUltraHdr::uhdrLoadLibrary / uhdrUnloadLibrary     ← dlopen libapsultrahdr
APSCaptureManager::doProcessImages / addFrameBuff / handlerPreviewMetaArrived
APSAlgoPipeline::getSurfaceOutBuffer
APSFileStorage::getDiskJobInfo
APSFormatConverter::{nv122NV21,p010LSB2NV12,quad2binning,resizeRaw,rotate,…}
APSRefFrameProcessor::doWaterMarkIfNeed / initWaterMarkInfoIfNeed
```

### 6.3 三条 HDR 路径（由 dump 名反推）

```
%sJPEG/%s_APS_JpegR_GainMAP_final_dump_%dx%d.rgb         ← JpegR 增益映射
%suhdr_%s_encoded_gainmap.jpg / turbohdr_*_encode_gainmap  ← 增益映射编码产物
%sturbohdr/%s_turbohdr_%dx%d_%02d.raw                    ← TurboHDR 中间帧
%shdrTransformDump/%s_rawdump_%dx%d_%lld_hdrtrans_src_in_p010.yuv
%sLocalHDR_%s_linearmask_%ux%u.data|png                  ← LocalHDR 线性掩膜
%snight/%s_rawhdr_dump_w[%d]_h[%d]_lux[..]_out_darksight.raw  ← 夜景
%sbokehdump/%dgroup_NormalArcHdrOutput.yuv               ← 人像 HDR
```

对应关系：
- **TurboHDR**：RAW 域多帧（短/中/长曝光），ArcSoft 算法，输出高动态 P010/RAW；
- **LocalHDR**：在 YUV/线性域做区域色调，产出 `local.hdr.linear.mask`（尾部条目）+ 144 B `local.hdr.meta.data`；
- **JpegR/UltraHDR**：以 BasicTone 后的 SDR 为基准图，`generateGainMap` 生成增益映射，`jpegrCodec` 封装成 **标准 Ultra HDR JPEG**（XMP 含 `GainMapMin/Max`、`HDRCapacityMin/Max`、`OffsetHDR/SDR`，Android/Apple 生态通用），同一份增益映射再通过 OCS 回传给应用写进私有尾部。

### 6.4 BasicTone：SDR 基准是怎么来的

`libBasicTonePhoto.so` 内嵌 GLSL（`lookup3dLut`、`vigTableTexture`、`ditherTable`），配置来自 `odm/etc/camera/basictone/`：

| 目录 | 内容 | 实测尺寸/参数 |
|---|---|---|
| `lmt/BaseLut` | 基础 3D LUT | 3,145,728 B = **64³ × RGB × f32** |
| `lmt/LMTLut0..3` | 局部映射 LUT | ×4（`SimTool_*.ini`：`LMTLutNum=4`，`lut_size=64`） |
| `lmt/SC16Lut0..8` / `SC32Lut0..8` | 饱和/对比 LUT | 16³ / 32³ ×9（`Sat/Cont` 各 `-100/0/100`） |
| `lmt/CWCM16Lut*` / `CWCM32Lut*` | 色温/色调 LUT | 16³/32³ ×9（`CoWa/CyMa`） |
| `odt/ODT_Photo` / `ODT_Dolby` | 输出显示变换 | 各 3,145,728 B = 64³ f32 |
| `vig/VigTab_{Main,Tele,UTele,Wide}` | 暗角表 | **13 × 17**（`Str10bit=2.0`） |
| `setting/SimTool_*.ini` | 管线开关/参数 | `LMT/SC/CWCM/ODT/Vig/Merge` 全部 =1 |

顺序：`LMT → SC → CMCW → ODT → Vig → Dither`，整条链在 GPU 上跑（`BasicTone_OGL`、`BasicToneRender`）。**推断**：这正是尾部 `basictone.lmtlut.table` / `basictone.vig.table` 想保留的东西——把相机自己的 SDR 渲染参数带进文件，让图库/他机能按原厂曲线重渲染 SDR 基准（依据是条目名、LUT 尺寸与 BasicTone 管线的对应关系；图库实际如何使用这两个条目**未验证**）。

---

## 7. 文件封装

### 7.1 HEIC：`OplusHeifWriter`

`system_ext/lib64/liboplusheifwriter.so`（JNI，`android::OplusHeifWriter`）：

```
addGainMap(int,int) · addMotionPhoto(int,int,int,uint8_t*,uint32_t)
createLivePhoto(…)
createXmp(uint32_t) · mXmpDataHead / mXmpDataTail
mime: image/heic, video/mp4, image/android.heic
codec: c2.qti.hevc.encoder, tile-height / grid-cols / grid-rows
```

- 主图：MediaCodec HEVC 编码 → 自研 muxer 写 HEIF（grid tile）。
- XMP：内置的 XMP 模板只看到 **Motion Photo**（`GCamera:MotionPhoto`、`MotionPhotoPresentationTimestampUs`），即动态照片标记。
- 增益映射：`addGainMap` 走独立 fd/偏移，这一层**没有** `tmap` / `urn:iso:std:iso:ts:21496` / `auxl` 字样 → 相机 HEIC 的 HDR 依旧靠私有尾部（`local.uhdr.gainmap.*` 或 LHDR meta）。

**但平台里有第二条 HEIF 通路**（本轮重要的二次发现）：

| 库 | 能力（字符串/符号） |
|---|---|
| `system_ext/lib64/liboplus_10bitHeif.so`（12 MB，Rust） | `expected tmap to have 2 dimg items`、`tmap was required but not found`、`Item:Semantic="GainMap"`、`hdrgm:Version="1.0"`、`baselineHdrHeadroom/alternateHdrHeadrooms`、`urn:mpeg:mpegB:cicp:systems:auxiliary:alpha`、`sato`/`grid`/`iovl`/`dimg`、`c2.android.hevc.decoder`、`crabbyavif` |
| `system_ext/lib64/liboplusImageHdrImpl.so` | `com/oplus/media/OplusImageHdrImpl`、`nativeDecodeGainmapAndMetadata`、`nativeDecodeBaseJpeg`、`imageHdrDemuxFile` |
| `system_ext/lib64/liboplus_heifconverter.so` | `OplusConvertHeif2Jpeg`（HEIC→JPEG，读 `exif_offset/exif_size`） |
| `odm/lib64/libapsultrahdr.so` | 含 `urn:iso:std:iso:ts:21496:-1` 命名空间（Google libultrahdr 的 ISO 支持） |

也就是说：**相机应用自己的 HEIC 封装不用标准 tmap，但系统具备 ISO 21496-1 + hdrgm 的读写栈**。调用方实测是图库：`my_stock/priv-app/OppoGallery2/OppoGallery2.apk` 的 `classes.dex/classes4.dex` 引用 `Lcom/oplus/media/OplusImageHdrImpl;`、`OplusImageHdrImpl$GainmapInfo`、`OplusImageHdrImpl.compressAlpha8`。**相机 APK 的 dex 不引用这套库**（相机的 10-bit 选项 `heic_8bits`/`heic_10bits` 仍走 `OplusHeifWriter` 那条路）。

**推断**：OPPO 图库**能读标准 ISO 21496 增益映射**（否则不需要 `GainmapInfo` 解码器），但相机自己不写标准 item——大概率是历史包袱 + 自家图库优先；这对 XDRemux「写标准 tmap 给 Apple、保留私有尾部给 OPPO」的双轨策略是正面证据。相机侧为何不用标准 item，仍需用 17.0.1.201 新样张确认。

### 7.2 JPEG：标准 Ultra HDR + 私有尾部

`libapsultrahdr.so` 是 Google libultrahdr（`uhdr_encode/decode`、`GainMapMin/Max`、`BaseRenditionIsHDR`），由 `APSUltraHdr::jpegrCodec` dlopen 调用 → 输出**标准 Ultra HDR JPEG**（APP1 XMP + MPF 增益映射）。同一份增益映射再由 OCS 回传，应用写进尾部作为「OPPO 生态自己的通道」。两条通道并存是 OPPO 与 Apple/Android 生态兼容的关键设计（**推断**：依据是两条路径同时存在，且 JPEG 侧 XMP 字段完整、尾部增益映射与之同源）。

### 7.3 私有尾部：`libgallery_fileextender.so` + `Storage.O()`

原生侧（符号未剥离）：

```
Container_beginWriter / Container_seek / Container_restorePosition
Container_getTag / getExtensionData / getOriginalData / isExtendFileType
Writer_setTag / Writer_setOriginalData / Writer_addExtensionData / Writer_endWrite
findTabStartOffset            ← 尾部索引从文件末尾反查
FileExtendedContainer::version / ExtInfo / copyAllExtensionData
nlohmann::json                ← manifest 是 JSON
```

Java 侧 `in.r`（`Storage.java`）的 `O(CameraPicture)` 是**唯一的打包入口**：

```java
helper = OplusFileExtenderHelper.creator(...);
helper.setTag("wtmk");  … 水印条目 …
helper.setTag("jxrs");
helper.setExtensionData("local.uhdr.gainmap.data", mUltraHDRGainMap)
      .setExtensionData("local.uhdr.gainmap.info", mUltraHDRGainMapInfo)
      .setExtensionData("basictone.info", mBasicToneInfo)
      .setExtensionData("basictone.vig.table",  mBasicToneVigTableData)
      .setExtensionData("basictone.lmtlut.table", mBasicToneTuneLutTableData)
      … 共 39 条 …
helper.close();
```

`setTag()` 的字符串 **就是 footer 里的厂商 tag**。

### 7.4 与真机样张的交叉验证（硬证据）

本机语料 `test-media/sources/oppo-camera-heic/IMG20260823103711.heic`（SHA-256 `96aa853a…52b0`）尾部实测：

```
…{entries JSON}… \x00 jxrs \x25\x01\x00\x00          ← footer: NUL + "jxrs" + u32(293)
basictone.info            8216 B
basictone.vig.table        884 B   ← 13×17×4 = 884，与 SimTool ini 的 VigTableHeight/Width 完全一致
local.uhdr.gainmap.info     80 B   ← 20 × f32（与本项目已知的 20 参数块一致）
local.uhdr.gainmap.data 151463 B
hdr.transform.data        4220 B
src.image              2302904 B
```

固件里的 entry 名、`setTag("jxrs")`、BasicTone 暗角尺寸（13×17）、gainmap info 的 20 float，四项在真实文件上同时对上——说明这条「固件静态分析 ↔ 文件字节」的链路是可复现的，而不是猜的。

---

## 8. 配置与调参层

`odm/etc/camera/` 共 **109 个顶层条目、2.5 GB**：

| 类别 | 例子 | 说明 |
|---|---|---|
| 硬件/几何 | `CameraHWConfiguration.config`、`eeprom_zf*_eeprom.bin`、`*_mapxy_33x25.bin`、`mtStereoParams*.bin` | 模组、标定、畸变/立体标定 |
| 色调 | `gamma_photo_hdr_conf.json`、`gamma_photo_sdr_conf.json`、`gamma_preview_hdr_conf.json`、`gamma_masterMode_quick_hdr_conf.json` | 逐摄（Main/UW/Tele/Utele/Front）× 逐 lux/zoom 的 1024 点 gamma 表 |
| BasicTone | `basictone/{lmt,odt,vig,setting}` | 64³/32³/16³ LUT + 13×17 暗角 + 抖动 |
| 模型 | `Vega_*.model`（人脸/人体/动物检测）、`Owl_Algo_model/`、`AIAE_Models/`、`AI*`、`aigc/`、`text_enhance_yuv_v1.tflite` | 检测/分割/超分等 |
| 人像 | `dualcam_capture_bokeh/`、`selfbokehParam.json`、`singleblur/`、`ancsegbase/`、`facerestore/` | 虚化与后处理 |
| 滤镜/风格 | `filters_lut/`、`meishe_lut/`、`basictone` | 大师/滤镜 LUT |
| 视频/防抖 | `eis_camera.vcfg`、`oplus_eis_camera.vcfg`、`video_ltm*.json`、`vainr_cfg.json`、`dolby_vainr_cfg.json` | EIS、局部色调、AI 降噪 |
| DNG | `dng/` | Pro RAW 输出配置 |
| 计算摄影开关 | `config/oplus_camera_config`、`config/oplus_camera_aps_config/*`、`config/camera_unit_config`、`camera_unit_feature_config.protobuf`、`camera_third_party_feature_config.protobuf` | 功能/算法开关 |

两点值得注意：

- **配置是加密/编码过的**：`config/oplus_camera_algo_switch_config`、`config/oplus_camera_config`、`config/*/zfmain` 起始为 `01 01 32 …` 高熵数据，zlib/lzma/bz2 均不可解，属 OPPO 私有封装；能直接读的只有 `CameraHWConfiguration.config`、`basictone/**`、`gamma_*.json` 这类 ASCII/JSON/INI。
- **调参可 OTA 升级**：`TuningParameterUpgradeService` + `odm/24019_{aec,af,awb,pd}_param_bins_force-timestamp` 空标记文件说明 tuning bins 支持热更新（目录当前为空，仅时间戳标记）。

相机相关系统属性（`my_product/build.prop`）：

```
ro.oplus.camera.defercap.support=1
ro.oplus.camera.defercap.all.quick.visible.support=1
ro.vendor.oplus.camera.isSupportLumo=1            ← 新影像管线开关（含义未公开）
ro.oplus.camera.ebadge.support=1
ro.oplus.system.camera_enhance_brightness_factor=1.3
ro.oplus.image.my_product.version=24019_1700_C.1.0.2026110819432240784302.259b6486
```

---

## 9. 未解问题与验证计划

| # | 问题 | 现状 | 下一步 |
|---|---|---|---|
| 1 | 相机 HEIC 的增益映射以什么容器结构存在（item/box） | `OplusHeifWriter.addGainMap` 存在但无 `tmap`/`auxl`；尾部有 `local.uhdr.gainmap.data`；平台另有 `liboplus_10bitHeif`（支持 tmap），但相机 dex 无引用 | 用本固件新拍的 HEIC 做 box 级对照；确认相机在哪种模式（10-bit HDR/HEIF 开关）下调用 `OplusImageHdrImpl`/`10bitHeif` |
| 2 | `local.uhdr.gainmap.info` 20 个 f32 的语义 | 80 B 已确认；`libAlgoProcess` 里有 `GainmapMetadata` 结构 | 用已知 ISO 21496 参数的文件反解字段顺序 |
| 3 | `basictone.info` 8216 B 的组成 | 只知含 tone 参数；`libBasicTonePhoto` 有 `BasicTone.cpp` 结构体 | 反汇编 `BasicToneAPI` 的序列化函数 |
| 4 | JPEG 是否同时带标准 XMP 与尾部 | 固件两条路径都在；样张库缺 17.0.1.201 的 JPEG | 抓一张 JPEG，比 `hdrgm:` 与 footer |
| 5 | quick JPEG 替换的文件级行为（是否原地重写、MediaStore 版本） | 有 `executeDeferJob`/`OffScreenDeferJobService` | 开 defer 拍图，监控 `content://` 与 mtime |
| 6 | `isSupportLumo` 指什么 | 只有属性名 | 在 `libAlgoInterface`/`libAlgoProcess` 里搜 Lumo 相关日志 |

---

## 10. 对 XDRemux 的意义

已确认/可直接复用的：

1. **尾部模型已被固件证实**：`Container/Writer` + JSON manifest + `NUL+tag+u32`，tag 取值 `wtmk`/`jxrs`。XDRemux 现有解析与重建逻辑与之一致；新增信息是 **tag 有分组语义**（水印组与主扩展组分开写）。
2. **条目语义更清楚了**：
   - `basictone.lmtlut.table` / `basictone.vig.table` 是相机 BasicTone 的 **LUT/暗角表**（13×17 暗角、64³/32³ LUT 家族）；
   - `local.uhdr.gainmap.info` = 20×f32 增益映射参数；
   - `hdr.transform.data`、`local.hdr.meta.data`、`src.local.hdr.linear.mask` 是 LocalHDR 链路的中间表示，**不是**增益映射。
3. **相机 HEIC 不用 ISO 21496、但图库能读标准增益映射**：这解释了为什么 XDRemux 需要自建 `tmap` 才能让 Apple 端识别 HDR——相机自己没写标准 item；同时 OPPO 图库通过 `OplusImageHdrImpl` + `liboplus_10bitHeif` 解码 `GainmapInfo`，说明「写标准 tmap」不会破坏 OPPO 生态，反而与系统解码栈对齐。转换时「保留私有尾部 + 另写标准 tmap」的双轨策略与厂商设计同构（**推断**）。
4. **10-bit HEIC 是相机的真实选项**（`heic_8bits` / `heic_10bits`、`com.oplus.10bits.heic.encode.support`、`PRE_KEY_10BIT_HEIC_ENCODE_FOOTER`）：XDRemux 若遇到 10-bit HEVC 主图的 OPPO HEIC，应按 10-bit 路径处理（不要在 8-bit 假设下重编码）。
5. **SDR 基准的确切来源**：不是简单色调曲线，而是 LMT→SC→CWCM→ODT→Vig 的 GPU LUT 链；若要「像素级还原 OPPO 的 SDR 底色」，`basictone/**` 的 LUT 就是权威数据（且部分已随文件进尾部）。
6. **可新增的兼容点**：`basictone.vig.table`（884 B）与 `basictone.lmtlut.table` 的保留/剥离策略值得单独建一档（当前策略按组粗粒度丢弃）。若未来要支持「回传 OPPO 后仍能按原厂 LUT 重渲染」，应考虑保留这两个条目并原样透传。

不宜过度推断的：

- OPPO 的 gain map 数值域/曲线与 ISO 21496 的 `GainMapMin/Max` 是否同一套（`edrScaleCalculator` 暗示有 EDR 缩放），需要样张实测后才能下结论。

---

## 附录 A：关键证据速查

| 结论 | 证据位置 | 关键串/符号 |
|---|---|---|
| 相机应用版本与规模 | `my_product/app/OplusCamera/OplusCamera.apk` | `versionName 7.006.317`，35 dex，171.7 MB |
| 613 个私有键 | `com/oplus/ocs/camera/CameraParameter.java`（jadx） | `"com.oplus.*"` |
| 扩展数据入口 | `com/oplus/camera/aps/util/CameraApsExtendData.java:139-141` | `EXTEND_DATA_UHDR_GAINMAP` 等 |
| 尾部打包 | `in/r.java:989-1022`（`Storage.java`） | `setTag("jxrs")`、39 条 `setExtensionData` |
| 尾部容器 | `libgallery_fileextender.so` | `Container_beginWriter`、`findTabStartOffset`、`nlohmann` |
| HEIC 写出 | `system_ext/lib64/liboplusheifwriter.so` | `addGainMap`、`c2.qti.hevc.encoder`、`GCamera:MotionPhoto` |
| Ultra HDR | `odm/lib64/libapsultrahdr.so` | `uhdr_encode`、`GainMapMin/Max`、`HDRCapacityMax` |
| 增益映射生成 | `odm/lib64/libAlgoProcess.so` | `APSUltraHdr::generateGainMap/jpegrCodec/edrScaleCalculator` |
| BasicTone LUT | `odm/etc/camera/basictone/` | `BaseLut` 3,145,728 B、`VigTableHeight=13` |
| 硬件规格 | `odm/etc/camera/CameraHWConfiguration.config` | `Parm[zfmain]=8.67;1.80;1.60` |
| 3A | `odm/lib64/libcam.oplus.3a.v3.so` | `AEWrapV3/AFWrapV3/AWBWrapV3/PDWrapV3` |
| CHI 节点 | `odm/lib64/camera/components/` | `CHISAT`、`CHIVIDEOLTM`、`CHIGPUNODE` |
| defer 拍照 | `build.prop`、`OffScreenDeferJobService`、`CameraUnitClient` | `ro.oplus.camera.defercap.support=1` |
| 真机尾部 | 本机语料 `IMG20260823103711.heic`（SHA-256 `96aa853a…52b0`） | footer `\0jxrs`、`vig.table=884`、`gainmap.info=80` |

## 附录 B：术语

- **OCS**：`com.oplus.ocs`，OPPO 相机 SDK（对外壳）+ 相机引擎契约层。
- **APS**：OPPO 的快照算法服务（vendor 侧 `libAlgoProcess` + `libAlgoInterface`；应用侧有同名 `ApsService` 前台服务承接结果）。
- **BasicTone**：相机输出的 SDR 基准渲染（3D LUT 链），其参数可随文件尾部携带。
- **LocalHDR / LHDR**：区域化色调映射 HDR 表示，产物是线性掩膜 + 144 B meta，不是增益映射。
- **JpegR / UltraHDR**：Google libultrahdr 的增益映射 JPEG 方案（标准 XMP + MPF）。
- **SAT**：多摄融合/视差补偿（`CHISAT` 节点、`mvgsat` 库），OPPO 侧用于多摄之间的画质与视差衔接。
- **defer**：先回 quick JPEG、后离屏重处理的拍照机制。
