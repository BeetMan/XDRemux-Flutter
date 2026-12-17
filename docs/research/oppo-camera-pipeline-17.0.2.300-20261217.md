# ColorOS 17.0.2.300 增量核对：相机 Palette、加密人像遮罩与封装库

> 旧基线：`PKJ110_17.0.1.201(CN01)_PKJ110_11.F.30_2300_202611110048.zip`
> 新固件：`PKJ110_17.0.2.300(CN01)_PKJ110_11.F.31_2310_202612080031.zip`（9,965,286,280 B）
> 日期：2026-12-17。方法：两个全量包分别解出 payload、EROFS、相机 APK、相册 APK，对同路径文件做 SHA-256 全量清单差分；对变更的原生库比较动态符号、字符串、ELF 字节差异，并用 jadx 1.5.7 定向阅读新相机/相册代码。
> 证据边界：**这是新固件的静态分析，没有拿到新固件拍出的新样张。** 下文「已核对」指二进制/代码里能直接对上；「推断」指从生产者与消费者两侧代码推得、尚无文件样本实测。
> 调色盘功能的交互、SDK 配方表、LUT 资源与原生两阶段详见专报：`docs/research/oppo-color-palette-17.0.2.300-20261217.md`。本报告保留全固件增量与文件格式总览。

---

## 0. 一页结论

1. **版本与安全补丁**：PKJ110 从 ColorOS 17.0.1.201（F.30）升到 17.0.2.300（F.31）；payload 安全补丁从 2026-11-01 变为 2026-12-01，硬件项目仍为 24019。相机 `com.oplus.camera` **7.006.317 → 7.006.430**；图库 `OppoGallery2` **17.24.76 → 17.31.12**。
2. **最需要关注的兼容变化在调色盘（Palette）链路**。新固件给 PKJ110 补上 `basictone/palette/{SDR,HDR}/SC16Lut0..8`、4 份 Palette INI、两张 meishe 调色 LUT；`libBasicTonePhoto.so` 增加 Palette SC LUT 分配、人像遮罩权重图、带遮罩的 3D LUT 映射和整条 GL 纹理渲染路径。旧库已有部分 Palette 基础设施，所以这是**显著扩产/落地，不是从零出现**。
3. **私尾新增/启用了加密（实为可逆 XOR 混淆）的人像遮罩**：新相机 APS 的原生日志和符号从旧版 `portrait_mask_jpeg` 改为 `portrait_mask_jpeg_crypt`；新相册能按 `filter.info` 版本选择：`< 5.2` 读明文 `portrait_mask_jpeg`，`>= 5.2` 且 `portraitMaskUsed != 0` 时读 `portrait_mask_jpeg_crypt` 并解混淆。它们是 `FileExtendedContainer` 私有尾部的**顶层扩展条目**，不是新的标准 HEIF item；归入主 `jxrs` 组是由调用路径推得，尚无新样张直接看到 footer。
4. **外层容器/旧接口没有断**：相机 `CameraParameter` 的 613 个 `com.oplus.*` 键逐项相同；相机应用 Java 侧的主尾部打包函数键名、顺序一致；随 APK 的 `libgallery_fileextender.so`、`libexif-jpeg-aps.so`、`libWaterMark-Jni.so` 字节相同；`libapsultrahdr.so`、`libarcsoft_turbo_hdr_raw.so`、`libapsjpeg.so` 字节相同。
5. **HEIF 标准增益图路径没有证据显示被相机启用**：`liboplus_10bitHeif.so` 仅 16 字节不同（GNU Build ID）；`libHeifEncoderWrapper.so` 仅 17 字节不同；`liboplusheifwriter.so` 长 4,096 B，导出符号不变，实质字符串变化集中在 EXIF 后处理的空输入/重复执行保护与互斥锁。相机 HEIC 仍应优先按「私有尾部 + OplusHeifWriter」模型理解。
6. **XDRemux 已做配套修补**：新增的 `portrait_mask_jpeg_crypt`（以及此前列表漏掉的明文 `portrait_mask_jpeg`）归入人像编辑条目，避免 `PreserveWithoutPortrait*` 把可逆混淆的人像数据当普通不识条目保留；`filter.info` 5.2 字段布局未变，详情解析器继续适用并加了回归测试。见 §6。

---

## 1. 版本、分区与差分范围

### 1.1 新包元数据

| 项 | 17.0.1.201（旧） | 17.0.2.300（新） |
|---|---|---|
| `payload_properties.txt` 的 `ota_target_version` | `PKJ110_11.F.30_2300_202611110048` | `PKJ110_11.F.31_2310_202612080031` |
| `security_patch` / `security_patch_vendor` | 2026-11-01 | 2026-12-01 |
| `oplus_separate_soft` | 24019 | 24019 |
| `my_manifest/build.prop`：`ro.build.display.id` | `PKJ110_17.0.1.201(CN01)` | `PKJ110_17.0.2.300(CN01)` |
| `ro.build.fingerprint` 的 incremental | `V.9f5ecc_1cf914d_1ce5d22` | `V.26e7cbb_8ad8e_2557c` |
| 安全补丁（框架 prop） | 2026-11-01 | 2026-12-01 |

新 payload 的 `METADATA_SIZE=360588`、`man_size=360564`，同样遵循旧的 `24 + manifest + 267` 数据起点布局；分区数 51，名称集合与旧的相同。

### 1.2 有变化的相机相关文件

只列与相机/封装直接相关的；全量机读差分在 `research-artifacts/oppo-firmware-17.0.2.300-20261217/oppo-17.0.2.300-vs-17.0.1.201-diff.{json,txt}`。

| 文件 | 旧字节数 | 新字节数 | 结果 |
|---|---:|---:|---|
| `my_product/app/OplusCamera/OplusCamera.apk` | 171,668,493 | 173,770,235 | 7.006.317 → 7.006.430 |
| `my_stock/priv-app/OppoGallery2/OppoGallery2.apk` | 386,659,540 | 386,124,819 | 17.24.76 → 17.31.12 |
| `odm/lib64/libBasicTonePhoto.so` | 538,400 | 591,520 | +53,120，新增 Palette/遮罩路径 |
| `my_product/lib64/libCombineLut.so` | 429,512 | 446,632 | +17,120，新增 ClassicLut/重写 Palette 路径 |
| `my_product/lib64/libPalette-Jni.so` | 1,033,872 | 1,033,904 | +32，导出符号不变，主要是重新构建 |
| `odm/lib64/libAlgoProcess.so` | 7,160,952 | 7,160,960 | +8，新增加密遮罩、HDR 开关/日志 |
| `odm/lib64/libAlgoInterface.so` | 60,442,256 | 60,540,560 | +98,304，算法更新（§5） |
| `odm/lib64/libapsdngsdk.so` | 924,200 | 1,036,896 | +112,696，导出符号集合相同 |
| `odm/lib64/libapsultrahdr.so` | 450,664 | 450,664 | **SHA-256 完全相同** |
| `odm/lib64/libapsjpeg.so` | 365,064 | 365,064 | **相同** |
| `system_ext/lib64/liboplusheifwriter.so` | 178,200 | 182,296 | +4,096，仅 EXIF 后处理变化（§4） |
| `system_ext/lib64/liboplus_10bitHeif.so` | 12,156,280 | 12,156,280 | 仅 16 字节不同（Build ID） |
| `system_ext/lib64/libHeifEncoderWrapper.so` | 22,896 | 22,896 | 仅 17 字节不同，字符串/导出符号相同 |
| `system_ext/lib64/liboplusImageHdrImpl.so` | 19,128 | 19,128 | **相同** |
| `system_ext/lib64/liboplus_heifconverter.so` | 56,656 | 56,656 | **相同** |
| `odm/etc/camera/CameraHWConfiguration.config` | 274,161 | 274,161 | **相同** |

整个差分覆盖 `system system_ext product vendor odm my_product my_stock my_heytap my_region my_manifest` 十个分区根，按相对路径、类型、大小、SHA-256（符号链接按目标）逐项比对。新旧清单分别约 2.7 MB，原始哈希在 artifacts 的 `manifest-{old,new}.tsv`。

---

## 2. 相机应用与 OCS 契约

- `apktool.yml`：versionCode 两者都是 60000，versionName **7.006.317 → 7.006.430**。APK 内 dex 从 35 个增至 36 个；`com/**` 下 jadx 产出 9,004 → 8,995 个 Java 文件（反编译失败数会浮动，这个差值只用于量级参考，不代表删了业务类）。
- APK 内 `lib/arm64-v8a` 仍是同样 36 个 `.so`，没有新增。只有 `libSplashBufferUtils.so`、`liblibBufferUtils.so`、`liblibCommonUtils.so` 三个通用工具库哈希变了且大小不变；**`libgallery_fileextender.so`、`libexif-jpeg-aps.so`、`libWaterMark-Jni.so`、`libIccProfileJni.so`、`libJniMetaTransform.so`、`libimage-native-lib.so` 等 33 个字节相同**。
- `com/oplus/ocs/camera/CameraParameter.java`：新旧引号字符串字面量集合完全一致（总 distinct 711，其中 `com.oplus.*` **613** 个）。反编译里局部变量 `t4 → t10` 这类差异只是寄存器重命名，不是契约变更。
- `Storage.O(CameraPicture)` 的新混淆名是 `kn/u.java`（旧 `in/r.java`）。它使用 `OplusFileExtenderHelper.creator(...)`，先 `setTag("wtmk")` 写水印组，再 `setTag("jxrs")` 写主扩展组；新旧都量到 **41 个 `setExtensionData` 调用点（40 个不同字符串键 + 1 个 `EventConstant.KEY_FILTER` 常量）**，键名和链式顺序逐个相同。包括：
  `filter.info`、`local.uhdr.gainmap.data/info`、`basictone.info`、`basictone.vig.table`、`basictone.lmtlut.table`、`hdr.transform.data`、`local.hdr.meta.data`、`src.image`、`rear/front.depth*`、`watermark*` 等。
- `CameraApsExtendData` 仍是 47 个字段，没有新增 `mPalette*` 或 `mPortraitMaskCrypt*` 字段。
- 结论：**应用侧私有扩展的键名协议未改**；新遮罩由原生 APS 路径写入同一个私有尾部，见 §3。应用层 Java 打包函数不负责它，所以只搜相机 dex 会漏掉。

---

## 3. 本次最重要的新格式事实：Palette 人像遮罩

### 3.1 生产者：新 `libAlgoProcess.so`

旧、新原生库的日志/格式字符串差异（完整字符串在 artifacts，关键项如下）：

| 旧 17.0.1.201 | 新 17.0.2.300 |
|---|---|
| `[disk] portrait_mask_jpeg attached size=%d portraitMaskUsed=%d` | `[disk] portrait_mask_jpeg_crypt attached size=%d portraitMaskUsed=%d version=%.1f` |
| `[disk] filter.info attached size=%zu isPalette=%d paletteAlgoUsed=%d portraitMaskUsed=%d` | 同上，末尾多 `version=%.1f` |
| `[palette] portrait_mask_jpeg encoded size:%d addr:%p cost=%d ms` | `[palette] portrait_mask_jpeg encoded size:%d addr:%p version=%.1f cost=%d ms` |
| `portrait_mask_jpeg_addr/size` | `portrait_mask_jpeg_crypt_addr/size` |

新增符号/字符串：`android::encryptPortraitMaskJpeg(unsigned char*, int)`（符号名 `_ZN7android23encryptPortraitMaskJpegEPhi`）、`loadPortraitMaskJpegXorKey`、`xorPortraitMaskJpegInPlace`、`portrait_mask_jpeg_crypt`、`com.oplus.aps.portrait.mask.xor.key`，以及 `[palette] portrait_mask_jpeg xor ... ok`、`[palette] portrait_mask_jpeg xor 32/224 ok` 日志。同版本 `libAlgoInterface.so` 也新增 `remove paletteInit/paletteProc/paletteUninit pipeline failed`、`[palette][basic_tone] copy srcImage ok ...` 等，说明 Palette 已接入 APS/BasicTone。

**这些字符串在旧库中不存在 `_crypt` 版本；新相机应用中不存在这些串，在所查的原生库中唯一新生产者是 `odm/lib64/libAlgoProcess.so`。** 结合相册按顶层扩展键读取（下节），可判定遮罩作为 `FileExtendedContainer` 私尾的独立 entry 保存，而不是塞进 `filter.info` 的二进制结构。旧库/新库的明文、混淆日志并存，实际用哪条由运行时版本/模式决定，这一点仍待样张确认。

### 3.2 消费者：新 Gallery 17.31.12

新 APK 的 `classes17.dex`（jadx 输出 `work-17.0.2.300/decomp/gallery17/sources/com/oplus/aiunit/vision/`，类名为 R8 混淆名，只对 17.31.12 有效）：

- `k6n` + `g4n.c(byte[])`：仍是旧的 19 成员小端结构读取，字段顺序、类型、版本门槛完全一致。`i6n.toString()` 标签依次为版本 `a`、强度 `b`、方向 `c`、镜像 `d`、软光开关/类型 `e,f`、滤镜开关/类型 `g,h`、色温 `i`、lux `j`、饱和 `k`、`isPalette l`、`paletteAlgoUsed m`、`portraitMaskUsed n`、`tone o`、模式 `p`、三个亮度 `q,r,s`。**5.2 没有增加结构成员**。
- `fh80.a(g4n)`：读顶层 `portrait_mask_jpeg_crypt`，密钥来自 `b8e.g("camera_portrait_mask_xor_key", null)` 的逗号分隔十进制字节。若密钥非空，逐字节解密：仅当 `i % 256 < 32` 时 `buf[i] ^= key[i % key.len] ^ (i & 0xff)`。然后要求解出 JPEG 的 `FF D8` 开头，并找 `FF D9` 结尾截断到 EOI；失败记录 `PortraitMaskCrypt` 并返回空。
- `gan.d(...)`：只有 `filter.info.version >= 5.0` 且 `portraitMaskUsed == 1` 才取遮罩。`version >= 5.2` 走 `fh80.a`（`portrait_mask_jpeg_crypt`）；否则从同文件取明文 `portrait_mask_jpeg`。
- `hwb0.b(...)`（`SaveColorPaletteInfoTask`）：相册重存调色盘编辑时，`version < 5.2` 把旧明文遮罩写回为 `portrait_mask_jpeg`；`>= 5.2` 且 `portraitMaskUsed == 1` 时从临时文件复制已存在的 `portrait_mask_jpeg_crypt`。这两个名字都直接传给 `FileExtendedContainer.getExtensionData/addExtensionData`，**是文件私有扩展的顶层 entry 名**。

据此可写成兼容判定（生产者端为静态推断，消费者端是已反编译代码）：

```
若 filter.info.version >= 5.2 且 portraitMaskUsed == 1:
    调色盘人像遮罩在 jxrs 尾部的 "portrait_mask_jpeg_crypt"
    可逆 XOR（每 256 字节仅前 32 字节被混淆）→ JPEG FF D8 ... FF D9
若 5.0 <= version < 5.2 且 portraitMaskUsed == 1:
    旧条目 "portrait_mask_jpeg"，明文 JPEG，可带额外字节，取到首个 EOI
否则:
    没有调色盘人像遮罩
```

补充：

- 所谓 `crypt` **不是安全加密**，是带固定系统属性密钥的可逆混淆；密钥在真机上的取值不包含在静态包里，本报告不猜测其数值。
- 该遮罩与 `front.hair.mask`、`rear.depth` 等 Apple/OPPO 景深编辑数据不同，它服务于调色盘对人像区域的权重渲染；没有它仍可显示/转换已经渲染好的主图，但 OPPO 图库再次编辑 Palette 时可能失去人像保护范围。
- **未实测**：哪种拍摄模式会产出 5.2、实际 `filter.info` 长度是否仍为 228、真实加密遮罩的字节长度/熵、以及它在 footer 中归 `jxrs` 还是 `wtmk` 组。需要一张 17.0.2.300 新样张验证。静态证据已足以让解析/策略代码预留该名字。

---

## 4. BasicTone 与 Palette：新固件实际补了什么

### 4.1 新增资源（`odm/etc/camera`）

- `basictone/palette/SDR/SC16Lut0..8`、`basictone/palette/HDR/SC16Lut0..8`：18 个常规文件，每个 **49,152 B**，恰为 `16³ × 3 × f32`，数值域实测 `[0.0, 1.0]`。每个 `SDR/SC16LutN` 与对应 `HDR/SC16LutN` **SHA-256 相同**（即 9 份唯一内容），但 9 份都与旧 `lmt/SC16Lut0..8` 不同；不是旧文件的复制。SDR/HDR 两份是否预期由运行时不同路径选用、或只是同身分发，静态不能判定。
- 新 INI 4 个：`setting/SimTool_Palette_Photo_Normal.ini`、`_Night.ini`、`_Portrait.ini`、`SimTool_Preview_Palette_Normal.ini`。三份 Photo 配置都是 `lut_size=16, SCLutNum=9`，开关 `LMT=0, SC=1, CWCM=0, ODT=0, Vig=0, Merge=0`，`[forAppSwitch]` 全 1；Preview 配置只有 `[PaletteSCLut]`，不含完整后处理链。旧的 `SimTool_Photo_Normal.ini` 是 `LMT=1, SC=0`、32³ SC 的普通照片路径，未被替换。
- `meishe_lut/` 从 111 增至 113 项，新增 `hu_po.bin`、`qing_tou.bin`，各 824,183 B。它们已在旧研究里作为 Find X10 调色盘样张实际引用的 `filterType` 出现，现在随 PKJ110 新固件落地。
- 旧 `basictone/lmt|odt|vig|setting` 的既有资源未出现在 modified 列表，仍原样存在。

### 4.2 原生代码

| 库 | 观察到的新增/变化 |
|---|---|
| `libBasicTonePhoto.so` | 新动态符号 `BasicTone::PaletteSCLutMalloc()`、`PaletteSCLutFrameMalloc()`、`BasicTone_OGL::loadLut(CamMode, char const*, bool)`、`preparePortraitMask(ProcessParam*)`、`process_CPU/processCore_CPU/processTextureCore/process_with_texture`、`Map3dlut_{8u_nv21,hbv16_rgb,10u_rgb}_with_mask`、`setPortraitMaskParams`、`BasicToneRender::process_mask/processTexture` 等。新 GLSL 片段包含 `portraitMaskTexture`、`maskWeight = 1 - mask*(1-portraitWeight)`、`mix(src,lut,weight)`；日志有 `Using_PalettePath`、`PaletteSCLutMalloc`、`merge 3dlut with mask`、`SimTool_Palette_Photo_Normal/Night/Portrait.ini`、`[MASK_DEBUG]`。 |
| `libCombineLut.so` | 旧库已含 `BasicTonePaletteMalloc/ProcessNext`、`PaletteSCLut`、`only palette...` 等，不能称「以前没有 Palette」。新版版本串由 `LibVersion:2025-10-15 10-00` 变为 `2026-09-30 14-00`；新增 `Param_BasicTone_CPU::ClassicLutMalloc()`、`%s/LMTClassicLut`、`m_PalettePath`、`pcPalettePath`、`only palette for global tone!`，移除 `readXMLBin()`。说明 Palette 与经典 LMT 路的组合逻辑重写。 |
| `libPalette-Jni.so` | 只多 32 B，2245 个定义动态符号集合不变；可读字符串差异主要是源路径/构建（`24095_17.0.0.3...`），本版没有足够证据称底层 JNI 语义大改。 |
| `libAlgoProcess.so` / `libAlgoInterface.so` | 出现 Palette 初始化/处理/卸载日志、`palette_src_image_orientation`、把 srcImage 复制给 BasicTone、`filter.info ... isPalette/paletteAlgoUsed/portraitMaskUsed`、遮罩编码与混淆。 |

### 4.3 对成片与 XDRemux 的含义

- PKJ110 新固件的调色盘照片会实际使用新 SC16 LUT 与人像权重混合，**不能再把所有成片的 SDR 基准都当成旧 `LMT→SC→CWCM→ODT→Vig` 固定链的产物**；但主图仍是已经渲染好的 SDR/Ultra HDR JPEG/HEIC 字节。XDRemux 的透传/重封装只要不重算调色像素，就不需要复刻 GPU LUT；若将来做「从原片重建 SDR 基准」或还原 Palette 效果，需要把这组 masked LUT 纳入。
- `basictone.info`、`basictone.lmtlut.table` 等尾部名未变；`libBasicTonePhoto` 新增的 Palette 信息是否进入这些既有条目、或只体现在最终像素与 `filter.info`，目前没有新样张，不能仅凭符号断言。**未发现**应用 Java 层新增 `basictone.palette.*` 这类顶层键。

---

## 5. 其它相关原生变更（不是本次主线，但记录范围）

- `libAlgoProcess.so` 新增 4 个定义动态符号，除遮罩外还新增配置串：`com.oplus.aps.final.bitmap.localhdr.uhdr.gainmap.enable`、`com.oplus.aps.quick.4xhex.chdr.enable`、`com.oplus.chdr.support.basenegev`、`com.oplus.aps.video.snapshot.dataspace.enable`、`com.oplus.aps.ref.uninit.delay.time`；新增 `hr_exif_info_{stage1,pickframe,hdrtransform,postprocess}_addr/size`、`hybridraw.exif.info.%s`、`R2J`、低内存等日志。属于 HDR/RAW EXIF 传递与配置增补；没有新增顶层 tail 键的证据（这些是原生内部数据/属性名）。
- `libAlgoInterface.so` 动态符号 +21/-8：`APSRTBNode` 的 fallback/reinit 异步保护与 metadata clone/free、`TurboRaw::isTurboStarryScene/parseStarryInfoMetaData`、人像美颜适配从旧 `sprd_fb12` 改泛化 `sprd_fb`、EDOF DCG 融合保持等。`libapsdngsdk.so` 体积增加但 1885 个定义动态符号集合无增删，字符串出现 Android `external/dng_sdk/source/*.cpp` 路径，倾向构建/版本更新而非新 ABI；未逐指令反汇编。
- `odm/etc/camera/config/oplus_camera_{algo_switch,aps}_config`、`oplus_camera_config`、`oplus_camera_preview_decision_config.json`、`oplus_preview_decision_params.json` 有改动；前三个仍是私有高熵封装，不能从 diff 直接读出新开关。大量 sensor tuning bin、AEC/AF/PD 参数、`com.oplus.node.sstab*` 哈希变化，但多数同大小（很可能随新 tuning 重建）；`CameraHWConfiguration.config` 内容不变。
- `my_product/build.prop`：`ro.oplus.camera.defercap.support=1`、`isSupportLumo=1`、`enhance_brightness_factor=1.3`、`persist.sys.feature.localhdr_version=2` 等相机相关属性新旧相同（变化的是镜像版本/日期类字段）。`AONService.apk` 与其数个 native 模型/工具库有更新，本次未深入其语义。

---

## 6. XDRemux 配套修改与验证

### 6.1 发现的具体缺口

`xdremux/rust/src/container.rs` 的 `PORTRAIT_EDITING_ENTRY_NAMES` 原先既没有旧明文 `portrait_mask_jpeg`，也没有新 `portrait_mask_jpeg_crypt`。其后果是当用户显式选 `PreserveWithoutPortrait`（4）或 `PreserveWithoutPortraitOrPrivateHdr`（5）时，这两个真实携带人像区域信息的条目会被当成「非人像、未知但保留」；`Compact` 也不会带上它们。`crypt` 只是可逆 XOR，不能据名字当作密文安全保留。

### 6.2 修改

- `xdremux/rust/src/container.rs`：把 `portrait_mask_jpeg`、`portrait_mask_jpeg_crypt` 加入 `PORTRAIT_EDITING_ENTRY_NAMES` 并注明依据。由此：
  - `Preserve` / 默认 OPPO 兼容：仍逐字节保留（含新遮罩与内嵌 crypt 数据，图库可继续读取）；
  - `Compact`：保留水印 + 人像编辑条目（含两种遮罩）；
  - `PreserveWithoutPortrait`、`PreserveWithoutPortraitOrPrivateHdr`：两种遮罩都去掉；
  - `Off` 等其它策略不因这两项单独改变。
- 新增单测 `portrait_mask_policies_cover_plaintext_and_encrypted_palette_masks`。
- `xdremux/rust/src/oppo_details.rs`：解析逻辑无需改；更新注释并用合成 v5.2 `filter.info` + `portrait_mask_jpeg_crypt` 新增回归 `palette_v52_filter_and_encrypted_mask_entry_are_reported`，确认 `entries` 能列出新条目、`version=5.2`、`palette/tone/captureMode` 旧字段照常读取。
- 文档：`docs/modules/photo-details.md`、`docs/formats/oppo-proxdr.md` 同步记录。

### 6.3 验证结果

- `cargo test --manifest-path xdremux/rust/Cargo.toml --lib container::tests::` → **13 passed, 0 failed**。
- `... --lib oppo_details::tests::` → **9 passed, 0 failed**。
- `rustfmt --edition 2021 --check` 对两个修改的 `.rs` 通过。
- 日志：`research-artifacts/oppo-firmware-17.0.2.300-20261217/cargo-test-{container,oppo-details}.log`。未运行需要真机样本的整套集成测试；没有新固件实际照片，不能声称已完成端到端转换验证。

---

## 7. 复现、产物与踩坑

### 7.1 目录

- 新包解包：`/Volumes/MacData/ColorOS/firmware/work-17.0.2.300/{payload.bin,img,root,apk,apktool_camera,decomp/camera,decomp/gallery17}`。
- 旧基线仍保留在 `/Volumes/MacData/ColorOS/firmware/work/{payload.bin,img,root,root-full}`，未覆盖。
- 机读证据：`research-artifacts/oppo-firmware-17.0.2.300-20261217/`：
  - `manifest-old.tsv`、`manifest-new.tsv`：每路径类型/字节数/SHA-256；
  - `oppo-17.0.2.300-vs-17.0.1.201-diff.txt` / `.json`：新增、删除、哈希变化；
  - `symbols/*.syms`：关键库 `nm -D --defined-only` 的旧/新符号集合；
  - `tools/hash_tree.py`、`tools/diff_manifests.py`：可复跑清单工具。

### 7.2 命令骨架

```bash
FW='/Volumes/MacData/ColorOS/firmware'
ZIP="$FW/PKJ110_17.0.2.300(CN01)_PKJ110_11.F.31_2310_202612080031.zip"
NEW="$FW/work-17.0.2.300"
mkdir -p "$NEW"/{img,root,apk,decomp,tools}
unzip -q -o "$ZIP" payload.bin payload_properties.txt care_map.pb -d "$NEW"
python3 XDRemux/references/oppo-firmware-tools/extract.py "$NEW/payload.bin" "$NEW/img" \
  system system_ext product vendor odm my_product my_stock my_heytap my_region my_manifest
# 注意 --overwrite：见下节
for p in system system_ext product vendor odm my_product my_stock my_heytap my_region my_manifest; do
  fsck.erofs --extract="$NEW/root/$p" --overwrite "$NEW/img/$p.img"
done
jadx -d "$NEW/decomp/camera" --no-res --no-imports "$NEW/root/my_product/app/OplusCamera/OplusCamera.apk"
unzip -q -o "$NEW/root/my_stock/priv-app/OppoGallery2/OppoGallery2.apk" 'classes*.dex' -d "$NEW/gallery_dex"
jadx -d "$NEW/decomp/gallery17" --no-res --no-imports "$NEW/gallery_dex/classes17.dex"

ART=XDRemux/research-artifacts/oppo-firmware-17.0.2.300-20261217
python3 "$ART/tools/hash_tree.py" "$ART/manifest-new.tsv" \
  system="$NEW/root/system" odm="$NEW/root/odm" my_product="$NEW/root/my_product" ... # 十个分区
python3 "$ART/tools/diff_manifests.py" "$ART/manifest-old.tsv" "$ART/manifest-new.tsv" "$ART/oppo-17.0.2.300-vs-17.0.1.201"
```

### 7.3 两个解包坑（复现时务必知道）

1. **旧基线 `work/root/my_product` 原本只解出 109 个普通文件，不完整。** 本次没有拿它直接比：另解到 `work/root-full/my_product`（`fsck.erofs --extract=... --overwrite`），得到 **3,594** 个文件、约 1.9 GB。旧 `work/apk/oplus_camera` 也只是选择性解出的；本次新 APK 全量解包，比较 APK 内库时使用两侧 `apktool_camera/lib`。
2. 新 `my_product.img` 首次 `fsck.erofs --extract=root/my_product` 在 EUEX 区域报 `File exists` 并中途失败（当时只有 108 个文件）；加 `--overwrite` 重跑正常结束，得到 **3,587** 个普通文件。其它九个分区一次成功。若不加 `--overwrite`，差异报告会出现大量伪「新增」。

---

## 8. 待实测清单（需要 17.0.2.300 真机样张）

| 优先 | 要确认的事 | 预期证据 |
|---|---|---|
| P0 | 新调色盘/人像模式是否实际写出 `filter.info version=5.2` + 顶层 `portrait_mask_jpeg_crypt` | 新样张尾部条目清单、`filter.info` 前 4 字节 f32、与 5.1 旧样张对照 |
| P0 | crypt 条目的真实长度、前2字节解密后是否 `FF D8`、末尾 `FF D9` 截断；实际密钥长度 | 真机属性/解密脚本验证；本报告只给出相册消费算法，不猜测设备密钥 |
| P1 | Palette 成片是否仍按旧 `local.uhdr.gainmap.*` 私有方式承载 HDR，还是启用标准 `tmap`/`hdrgm` | 新 HEIC/JPEG box 与尾部对照；目前库层无启用标准 tmap 的迹象 |
| P1 | Palette 模式下 `basictone.info` / `lmtlut.table` 的内容是否改变、`filterType` 引用新 `hu_po/qing_tou` 时 SDR 基准如何应用新 SC16 LUT | 样张像素 + `filter.info` + 尾部 BasicTone 参数交叉核对 |
| P2 | XDRemux 保留原尾后用新相册重编辑 Palette，人像遮罩是否仍生效；Apple 输出去人像策略是否清除隐私数据 | 新图库回读测试、`PreserveWithoutPortrait*` 输出条目标签检查 |
