# 证据与复现：OPPO 相机拍照流程（2026-11-30）

> 问题：为 `oppo-camera-pipeline-20261130.md` 的每条断言提供可复核证据与复现步骤。
> 样本：固件 zip（见正文）；真机样张 `IMG20260823103711.heic`（SHA-256 `96aa853a382a325ab30f4be4e9be81566bcbbf71342ac6a9559c755400ec52b0`），存放在工作区根的本机语料目录 `test-media/sources/oppo-camera-heic/`，按 `fixtures/README.md` 的样本政策**不入库**。
> 结论状态：除另标 **推断** 外，本文条目均为 **已实测**（macOS 27.2.1 / arm64，2026-11-30）。
> 方法：macOS 27.2.1 / arm64，固件分区静态提取 + APK 反编译 + 真机样张尾部逐字节比对。
> 复现工具：[oppo_payload_extract.py](../../tools/research/oppo_payload_extract.py)（仅标准库）。

---

## 1. 复现环境与产物

| 项 | 值 |
|---|---|
| 固件 | `$FW/PKJ110_17.0.1.201(CN01)_PKJ110_11.F.30_2300_202611110048.zip`（9,975,159,312 字节） |
| 解包目录 | `$WORK/`（研究机上为 `/Volumes/MacData/ColorOS/firmware/work/`） |
| 分区镜像 | `$WORK/img/*.img`（EROFS，合计 12.4 GiB） |
| 解出的根 | `$WORK/root/{system,system_ext,product,vendor,odm,my_product,my_stock,…}` |
| APK 反编译 | `$WORK/decomp/camera/`（jadx 1.5.7，9,004 类） |
| APK 资源 | `$WORK/apktool_camera/`（AndroidManifest、`apktool.yml`） |
| 工具 | `tools/research/oppo_payload_extract.py`；`brew install sevenzip erofs-utils jadx apktool` |

### 1.1 复现命令

```bash
REPO=/path/to/XDRemux-Flutter   # 仓库根
FW=/path/to/ota                 # 存放 OTA zip 的目录
WORK=/path/to/work              # 解包目录，需 ≥ 20 GiB 空闲
mkdir -p "$WORK" && cd "$WORK"
unzip -o -q "$FW/PKJ110_17.0.1.201(CN01)_PKJ110_11.F.30_2300_202611110048.zip" payload.bin

# 1) 列分区（名称/大小/operation 类型）
python3 "$REPO/tools/research/oppo_payload_extract.py" list "$WORK/payload.bin"

# 2) 解分区（多线程解 xz，写 sparse 镜像；数据区 base = 24 + manifest + 267）
python3 "$REPO/tools/research/oppo_payload_extract.py" extract "$WORK/payload.bin" "$WORK/img" \
    system system_ext product vendor odm my_product my_stock

# 3) EROFS → 目录（brew install erofs-utils）
for p in system system_ext product vendor odm my_product my_stock; do
  mkdir -p "$WORK/root/$p" && fsck.erofs --extract="$WORK/root/$p" "$WORK/img/$p.img"
done

# 4) 相机应用反编译（brew install jadx apktool）
jadx -d "$WORK/decomp/camera" --no-res --no-imports \
    "$WORK/root/my_product/app/OplusCamera/OplusCamera.apk"
apktool d -s -f -o "$WORK/apktool_camera" \
    "$WORK/root/my_product/app/OplusCamera/OplusCamera.apk"
```

---

## 2. payload.bin 结构实测

```
00000000: 4372 4155 0000 0000 0000 0002 0000 0000  CrAU  version=2
00000010: 0005 8387                                  manifest_size = 361351
24 + 361351 = 361375  ← payload_properties.txt 的 METADATA_SIZE
361375 + 267 = 361642 ← 真正的数据区起点（头颅 267 B 为 protobuf 头）
```

- manifest 顶层字段（generic protobuf 解码）：`3=4096`（块大小）、`4=9974797403`、`5=267`、`12=9`、**`13=分区数组`**、`14=1794234241`、`15=dynamic_partition_metadata`、`18="2026-11-01"`。
- `PartitionUpdate`：`1=name`、`2=run_postinstall`、`3=postinstall_path`、`4=filesystem_type`（声明 ext4，实际 EROFS）、`7=new_partition_info{1:size,2:hash}`、`8=operations`。
- `InstallOperation`：`1=type`、`2=data_offset`、`3=data_length`、`6=dst_extents`、`8=data_sha256_hash`；op 类型统计 `REPLACE_XZ 5749 / REPLACE 435 / ZERO 110 / REPLACE_BZ 78`。
- 验证：首个 op 的 xz 流从 `361642` 起，`lzma.LZMADecompressor().decompress()` 得 `eof=True, unused=0`，输出 2 MiB（`extents=[(0,512)]`）。
- 分区表（声明大小）：`system 1001 MiB / system_ext 889 / product 161 / vendor 621 / odm 3212 / my_product 1450 / my_stock 4520 / my_region 6.9 / my_manifest 0.7 / …`。

---

## 3. 应用层证据

### 3.1 版本/规模

```
apktool.yml: versionCode 60000, versionName 7.006.317
OplusCamera.apk: 171,668,493 B；classes.dex + classes2..35.dex（35 个）；lib/arm64-v8a/*.so ×36
jadx: com.* 下 9,004 个 .java（138 个类反编译失败）
```

`AndroidManifest.xml`（apktool）关键项：

```xml
package="com.oplus.camera" compileSdkVersion="36"
<service android:name="com.oplus.camera.aps.service.ApsService"/>
<service android:name="com.oplus.camera.feature.defer.js.OffScreenDeferJobService"/>
<service android:name="com.oplus.camera.upgrade.tunning.TuningParameterUpgradeService"/>
<service android:name="com.oplus.camera.feature.aiMasterWatermark.GalleryConnectionService"/>
<service android:name="com.oplus.camera.remote.RemoteService"/>
<permission android:name="com.oplus.camera.sandbox.permission.SANDBOX_PROVIDER" protectionLevel="signatureOrSystem"/>
```

### 3.2 `com.oplus.*` 键名前缀分布（`CameraParameter.java`，共 613 条）

| 前缀段 | 条数 | 示例 |
|---|---|---|
| `com.oplus.preview.*` | 127 | `com.oplus.preview.quick.jpeg` |
| `com.oplus.camera.*` | 83 | `com.oplus.camera.capture.mode`、`com.oplus.camera.defer.job.group.id` |
| `com.oplus.exif.*` | 53 | `com.oplus.exif.heic_quality` |
| `com.oplus.result.*` | 44 | `com.oplus.result.heif_process_in_aps` |
| `com.oplus.image.*` | 35 | — |
| `com.oplus.configure.*` | 23 | `com.oplus.configure.raw.control.value` |
| `com.oplus.feature.*` | 20 | `com.oplus.feature.photo.highPicture.enable` |
| `com.oplus.capture.*` 等 | 8 | `com.oplus.capture.*` |
| `com.oplus.watermark.*` | 7 | `com.oplus.feature.watermark.final.jpeg.size` |

### 3.3 延期拍照（defer）证据

```java
// com/oplus/ocs/camera/CameraUnitClient.java
public void addDeferJobParam(ImageReader, Image, CaptureResult, Map<String,String>)
public void addDeferJobParam(ImageReader, Image, Map<String,Object>)
public Map<String,String> executeDeferJob(int job, Map<String,String>)
public boolean registerCaptureDeferPictureCallback(CameraPictureCallback, Handler)
```

```
build.prop:
  ro.oplus.camera.defercap.support=1
  ro.oplus.camera.defercap.all.quick.visible.support=1
CameraParameter:
  "com.oplus.quick.jpeg" / "com.oplus.preview.quick.jpeg" / "com.oplus.quick.jpeg.switch"
  "com.oplus.camera.defer.picture.format" / "defer_job_level" / "capture_200m_defer_job_type"
```

---

## 4. 尾部条目 ↔ 应用字段完整映射

来源：`decomp/camera/sources/in/r.java`（`Storage.java`）`O(CameraPicture)`：

```java
OplusFileExtenderHelper h = OplusFileExtenderHelper.creator(...);
h.setTag("wtmk");   // 水印组
   … watermark 相关 …
h.setTag("jxrs");   // 主扩展组
   … 39 条 setExtensionData …
h.close();
```

| # | 尾部 entry 名 | `CameraApsExtendData` 字段 | OCS 键（`com.oplus.*`） |
|---|---|---|---|
| 1 | `local.hdr.linear.mask` | `cameraPicture.mLinearMask` | `com.oplus.linear.mask` |
| 2 | `watermark.master.params` | `mMasterWatermarkParams` | `com.oplus.watermark.master.params` |
| 3 | `src.local.hdr.linear.mask` | `mSrcLinearMask` | `com.oplus.src.linear.mask` |
| 4 | `crop.region` | `mSrcImageCropRegion` | `com.oplus.src.image.crop.region` |
| 5 | `local.hdr.meta.data` | `mLocalHDRData` | `com.oplus.local.hdr` |
| 6 | `hdr.transform.data` | `mHdrTransformData` | `com.oplus.hdr.transform.data` |
| 7 | `src.image` | `mSrcImage` | `com.oplus.src.image` |
| 8 | `scenery.image` | `mScenerySrcImage` | `com.oplus.scenery.src.image` |
| 9 | `src.image.block` | `mSrcImageBlock` | `com.oplus.src.image.block` |
| 10 | `watermark` | `mWatermark` | `com.oplus.watermark` |
| 11 | `watermark.config` | `mWatermarkConfig` | `com.oplus.watermark.config` |
| 12 | `rear.depth` | `mRearDepth` | `com.oplus.rear.depth` |
| 13 | `rear.spotlight` | `mRearSpotlight` | `com.oplus.rear.spotlight` |
| 14 | `rear.depth.config` | `mRearDepthConfig` | `com.oplus.rear.depth.config` |
| 15 | `front.depth` | `mFrontDepth` | `com.oplus.front.depth` |
| 16 | `front.depth.config` | `mFrontDepthConfig` | `com.oplus.front.depth.config` |
| 17 | `front.segment` | `mFrontSegment` | `com.oplus.front.segment` |
| 18 | `front.hair.mask` | `mFrontHairmask` | `com.oplus.front.hair.mask` |
| 19 | `front.matter.info` | `mFrontMatteinfo` | `com.oplus.front.matter.info` |
| 20 | `front.negevimg` | `mFrontNegevimg` | `com.oplus.front.negevimg` |
| 21 | `filter` | `mFilter` | `com.oplus.filter` |
| 22 | `depth.rule.config` | `mDepthRuleConfig` | `com.oplus.depth.rule.config` |
| 23 | `mesh.coord` | `mMeshCoord` | `com.oplus.mesh.coord` |
| 24 | `mesh.coord.config` | `mMeshCoordConfig` | `com.oplus.mesh.coord.config` |
| 25 | `watermark.capture` | `mWatermarkCoveredImage` | — |
| 26 | `group.photo.info` | `mGroupPhotoInfo` | `com.oplus.group.photo.info` |
| 27 | `group.photo.extraframelist` | `mGroupPhotoImages` | — |
| 28 | `group.photo.device` | `mGroupPhotoDevice` | — |
| 29 | `filter.info` | `mMeisheFilter` | — |
| 30 | `scenery.info` | `mArcScenery` | `com.oplus.arc.scenery` |
| 31 | `local.uhdr.gainmap.data` | `mUltraHDRGainMap` | `com.oplus.uhdr.gainmap` |
| 32 | `local.uhdr.gainmap.info` | `mUltraHDRGainMapInfo` | `com.oplus.uhdr.gainmap.info` |
| 33 | `basictone.info` | `mBasicToneInfo` | `com.oplus.basictone.info` |
| 34 | `basictone.vig.table` | `mBasicToneVigTableData` | `com.oplus.basictone.vig.table.data` |
| 35 | `basictone.lmtlut.table` | `mBasicToneTuneLutTableData` | `com.oplus.basictone.tune.lut.table.data` |
| 36 | `supertext.origin.image` | `mSuperTextOriginImage` | — |
| 37 | `supertext.correct.vertices` | `mSuperTextRectifyVertices` | — |
| 38 | `master.mode.preset.info` | `mMasterPresetInfo` | `com.oplus.master.preset.info` |
| 39 | `inspiration.image.url` | `mInspirationUrl` | — |

（另有 `watermark.color` = `mWatermarkColor` 在 39 条之前单独写入，实测样张中存在 `watermark.color`。）

赋值处：`com/oplus/camera/aps/util/CameraApsExtendData.java:139-141`

```java
this.mUltraHDRGainMap     = (byte[]) r.get(CameraParameter.EXTEND_DATA_UHDR_GAINMAP);
this.mUltraHDRGainMapInfo = (byte[]) r.get(CameraParameter.EXTEND_DATA_UHDR_GAINMAP_INFO);
this.mBasicToneInfo       = (byte[]) r.get(CameraParameter.EXTEND_DATA_BASICTONE_INFO);
```

---

## 5. 原生库证据

### 5.1 `libgallery_fileextender.so`（1.0 MB，应用内）

```
_ZN13Writer_setTag…            Writer_setTag
_ZN18Writer_endWrite            Writer_endWrite
_ZN23Writer_addExtensionData    Writer_addExtensionData
_ZN21Writer_setOriginalData     Writer_setOriginalData
_ZN10Container_beginWriter      Container_beginWriter
_ZN16Container_isExtendFileType Container_isExtendFileType
_ZN17Container_getExtensionData Container_getExtensionData
_ZN18findTabStartOffset         findTabStartOffset
N8nlohmann6detail…              manifest 用 nlohmann::json
字符串：FileExtendedContainer::version= / tabStartIndex: / ExtInfo / File size %lu
```

### 5.2 `liboplusheifwriter.so`（178 KB，system_ext）

```
_ZN7android15OplusHeifWriter10addGainMapEii
_ZN7android15OplusHeifWriter14addMotionPhotoEiiiPhj
_ZN7android15OplusHeifWriter15createLivePhotoEPhS1_jPcjS1_jiii
_ZN7android15OplusHeifWriter9createXmpEj · mXmpDataHead / mXmpDataTail
c2.qti.hevc.encoder · grid-cols / grid-rows / tile-height · image/heic
XMP 模板：x:xmpmeta + GCamera:MotionPhoto="1" + Item:Semantic="MotionPhoto"
无 tmap / urn:iso:std:iso:ts:21496 / auxl 字符串
```

### 5.2b `liboplus_10bitHeif.so`（12 MB，system_ext）—— 标准 10-bit HEIF / ISO 21496 栈

```
tmap:        "expected tmap to have 2 dimg items" / "invalid tmap items" / "tmap was required but not found"
gainmap:     Item:Semantic="GainMap" / Item:Semantic="Primary"
xmp:         hdrgm:Version="1.0" / hdrgm:BaseRenditionIsHDR="True"/"False"
headroom:    baselineHdrHeadroom:%f / alternateHdrHeadrooms:[
isoNamespace:urn:iso:std:iso:ts:21496:-1
derived:     grid / iovl / dimg / sato（"expected sato to between 0 and 32 dimg items"）
codecs:      c2.android.hevc.decoder / c2.android.av1-dav1d-decoder / crabbyavif
alpha aux:   urn:mpeg:mpegB:cicp:systems:auxiliary:alpha
```

调用方（`grep -l liboplus_10bitHeif`）：`liboplusImageHdrImpl.so`、`liboplus_heifconverter.so`、`liboplusaddvideocovr.so`（及其 32-bit 版）。
`liboplusImageHdrImpl.so` 导出 `com/oplus/media/OplusImageHdrImpl`：`nativeDecodeGainmapAndMetadata`、`nativeDecodeBaseJpeg`、`imageHdrDemuxFile`、`OplusImageHdrImpl$GainmapInfo`。
**相机 APK 的 dex 里没有引用这套库** → 相机输出与平台 HDR 解码是两条路。

### 5.3 `libapsultrahdr.so`（450 KB，odm）

```
uhdr_encode / uhdr_decode / uhdr_codec_private / uhdr_encoder_private
gainmap metadata: GainMapMin, GainMapMax, HDRCapacityMin, HDRCapacityMax, OffsetHDR, BaseRenditionIsHDR
N8ultrahdr5JpegR15generateGainMapE…  /  N8ultrahdr5JpegR12applyGainMapE…
photos_editing_formats::image_io::JpegSegmentProcessor（AOSP image_io 血统）
含 "urn:iso:std:iso:ts:21496:-1"（ISO 命名空间）
```

### 5.4 `libAlgoProcess.so` 关键符号（`nm -DC --defined-only`）

```
android::APSUltraHdr::generateGainMap(AlgoProcessData*)
android::APSUltraHdr::generateUltraHDRGainMap(ApsBufferPlanes&, ApsBufferPlanes&, buffer_info_t*, GainmapMetadata*)
android::APSUltraHdr::compressUltraHDRGainMap(buffer_info_t*, APSData*)
android::APSUltraHdr::applyGainmap(ApsBufferPlanes&, buffer_info_t const&, GainmapMetadata*, void*)
android::APSUltraHdr::fetchGainMap / jpegrCodec / jpegrSrcCodec / waterMarkSrcJpegrCodec
android::APSUltraHdr::edrScaleCalculator(LocalHDRData*)
android::APSUltraHdr::uhdrLoadLibrary / uhdrUnloadLibrary
APSCaptureManager::{doProcessImages, addFrameBuff, handlerPreviewMetaArrived, getPrevieResultByMultiBurstShot}
APSAlgoPipeline::getSurfaceOutBuffer
APSFileStorage::getDiskJobInfo
APSFormatConverter::{nv122NV21, p010LSB2NV12, p010MSB2NV21, quad2binning, resizeRaw, rotate, scale, yuv2rgb}
APSRefFrameProcessor::{doWaterMarkIfNeed, initWaterMarkInfoIfNeed, doDeferAlgoProcess}
android::hwJpegRegister(void*)
```

### 5.5 `libBasicTonePhoto.so`（538 KB）

```
./_BasicTone/BasicTone.cpp · BasicToneAPI.cpp · gpu/BasicTone_OGL.cpp · gpu/renders/BasicToneRender.cpp
GLSL: lookup3dLut(lutTexture, coord3D) / vigTableTexture / ditherTable
路径: %s/BaseLut · %s/LMTLut · %s/SC%dLut%d · %s/CWCM%dLut%d · %s/Photo/Sensor%d/LMTLut
BasicTone Lib Version: 2.0.0.1
```

### 5.6 `libcam.oplus.3a.v3.so`

```
AEWrapV3::getInstance · AFWrapV3::getInstance · AWBWrapV3::getInstance · PDWrapV3::getInstance
```

### 5.7 CHI 节点（`odm/lib64/camera/components/`）

```
com.oplus.node.sstabphoto.so     "2sat Tele case" "keyFrontCount" CHIGPUNODE
com.oplus.node.sstabdefer.so     (延迟)
com.oplus.node.sstabrealt.so     (实时)
com.oplus.node.mvgsat.so         CHISAT "SAT output pixel shift: x:%d, y:%d"
com.oplus.node.videoltm.so       CHIVIDEOLTM "AutoHDROnly" /data/vendor/camera/videoltm/
com.oplus.node.videoainr.so
com.oplus.node.depth.so / evaof.so / preview.so
com.oplus.stats.{aec,af,awb,pdlib}.so
libcamxoemsatwrapper.so / libcamxoemsatsoftwarefusionwrapper.so / libopluscolorsensorwrapper.so
```

### 5.8 HDR 相关 dump 名（`libAlgoInterface.so`）

```
%sJPEG/%s_APS_JpegR_GainMAP_final_dump_%dx%d.rgb
%sJPEG/%s_APS_JpegR_GainMAP_quick_dump_%dx%d.rgb
%suhdr_%s_encoded_gainmap.jpg
%sturbohdr/%s_turbohdr_%dx%d_%02d.raw
%sturbohdr/%s_turbohdr_%dx%d_%02d_%lld.raw
%sturbohdr/%s_spotlight_%dx%d.gray16
%shdrTransformDump/%s_rawdump_%dx%d_%lld_hdrtrans_src_in_p010.yuv
%sLocalHDR_%s_linearmask_%ux%u.data
%sLocalHDR_%s_linearmask_%ux%u.png
%snight/%s_rawhdr_dump_w[%d]_h[%d]_lux[%d]_out_darksight.raw
%sbokehdump/%dgroup_NormalArcHdrOutput.yuv
```

---

## 6. 配置层证据（`odm/etc/camera`，109 项 / 2.5 GB）

完整顶层清单：

```
AIAE_Models AiFace.json BodySeg.json CameraHWConfiguration.config DitherTabU8
M_FaceAttribute_RGB.model Owl_Algo_model Vega_Align_occlusion.model
Vega_Align_occlusion_snap.model Vega_Attribute_Face_RGB.model
Vega_Detect_AnimalBodyFaceEye_Gray.model Vega_Detect_BodyHead_Gray.model
Vega_Detect_CommonFace_BGR.model Vega_Detect_CommonFace_BGR_PZ.model
Vega_Front_Align_occlusion.model Vega_Refine_RectQuality_AnimalBodyFaceEye.model
Vega_Refine_RectQuality_AnimalBodyFaceEye_BGR.model
Vega_Refine_RectQuality_HumanBodyFaceEye_Gray.model
Vega_Track_AnimalsBodyFaceEye_Gray.model Vega_Track_FaceRect20cls.model
Vega_Track_FaceRect20cls_snap.model Vega_Track_HumanBody_Gray.model
aiboost_qnn_htp2.7.2_*.bin aigc anc anc_cl_kernel.cache anc_cl_kernel_ins.cache
ancbokehseg ancsegbase apk_resources asd basictone camera_engmode.xml
capture_bokeh_params.json capture_lutportrait_params.json capture_neonportrait_params.json
cfr_bin conf_tuning_params.json config distortionParams.bin dng dolby_vainr_cfg.json
dualcam_capture_bokeh eeprom_zf{front,main,tele,ultratele,ultrawide}_eeprom.bin
eis_camera.vcfg facerestore fb_default fb_model fb_original fdc_cl.cache fdc_lite_cl.cache
filters_lut filters_res fwk_config.json gamma_{masterMode_quick,photo,preview,quick}_{hdr,sdr}_conf.json
gesture gm_tcs3449_golden hybridraw_models license_release_fdc.lic livephoto_coverenhancer
{m,te,ute,wide}_*_mapxy_33x25.bin media_profiles.xml meishe_lut model model_fdc.data
{mt,mw,tt}StereoParams*.bin mvg_sat_config.json mwcs_model_params.bin neon_yuv_LUT_64.bin
omoji oplus_eis_camera.vcfg oplus_seg_sdk pfb_bin qnn_binary_*.bin salient2_seg.bin
self_ois.ocfg selfbokehParam.json selfbokehmodel.bin settings_fdc{,_lite}.txt singleblur
spectrum_test_data_golden sticker text_enhance_yuv_v1.tflite v10_vamm_sig_norm_*.bin
vainr_cfg.json video_ltm.json video_ltm_ctrl.json
```

`basictone/` 目录实测：

```
lmt/  BaseLut(3,145,728 B = 64³×3×f32) CWCM16Lut0..8 CWCM32Lut0..8
      LMTLut0..3 SC16Lut0..8 SC32Lut0..8 Photo
vig/  VigTab_Main VigTab_Tele VigTab_UTele VigTab_Wide
odt/  ODT_Dolby(3,145,728 B) ODT_Photo(3,145,728 B) ODT_Pre ODT_Video
setting/ Ditherout SimTool_{Dolby,Master,Photo_Master,Photo_Normal}.ini
         TriggerBIN TriggerBINPhoto_Sensor0..4
```

`setting/SimTool_Photo_Master.ini`：

```ini
[platform]  forUltra = 1   mergeSize = 64
[LMTLut]    lut_size = 64  LMTLutNum = 4
[SCLut]     lut_size = 16  SCLutNum = 9  Sat = -100/0/100/  Cont = -100/0/100/
[CMCWLut]   lut_size = 16  CMCWLutNum = 9  CoWa = -100/0/100/  CyMa = -100/0/100/
[ODTLut]    lut_size = 64  ODTLutNum = 2
[VigTable]  VigTableHeight = 13  VigTableWidth = 17  Str10bit = 2.0  Str8bit = 2.0
[Dither]    Dvig10bit = 5  Dvig8bit = 3  Dcvt = 1
[switch]    LMT=1 SC=1 CWCM=1 ODT=1 Vig=1 Merge=1
```

`CameraHWConfiguration.config` 片段：

```ini
[Project Info]  Project = 24019
[CameraIdConfig] NumLogicalCameras = 7;
  SensorNameList = zfmain; zffront; zfultrawide2; zftele2; zfultratele2; zfultrawide; zftele; zfultratele; zfmultispectral
  CameraTypeList = 0; 1; 2; 6; 26; 2; 6; 26; 20;
[EDOFParm]
  Parm[zfmain]      = 8.67; 1.80; 1.60; 15; 5.0
  Parm[zfultrawide] = 2.31; 2.05; 0.64; 3.5; 5.0
  Parm[zftele]      = 16.53; 2.10; 2.00; 10; 3.0
  Parm[zfultratele] = 24.85; 3.20; 0.80; 100; 5.0
[OemCamSupportType]
  IsTurboRawFeatureTypeList = 48;49;50;51
  IsZslBracketModeList = 0;34;36
  Is2DolFeatureTypeList = 50;61;62;66;73;74;77;78;79
[OemSupportedCustomRAWFullSizes] zfmain = 8192;6144 …
```

配置可读性：

| 文件 | 可读性 | 首字节 |
|---|---|---|
| `CameraHWConfiguration.config` | ASCII | `#Configuration info` |
| `basictone/**`（LUT/ini） | 二进制 LUT + ASCII INI | f32 表 / `[platform]` |
| `gamma_*.json` | JSON | `{"MainGammaSet":…}` |
| `config/oplus_camera_config` | **不可读**（私有加密/编码） | `01 01 32 bc a5 ca …` |
| `config/oplus_camera_algo_switch_config` | **不可读** | 高熵（zlib/lzma/bz2 均失败） |

---

## 7. 真机样张交叉验证

本机语料 `test-media/sources/oppo-camera-heic/`（38 张 OPPO 相机 HEIC，工作区根，不入库）。尾部 footer 一律为 `NUL + tag + u32`：

```
IMG20260802135928.heic → \0 jxrs 0x125
entries: local.hdr.linear.mask(476868) local.hdr.meta.data(144) private.emptyspace(4) watermark.device(47)
```

`IMG20260823103711.heic`（含 basictone 全量条目）：

| entry | length | 说明 |
|---|---|---|
| `basictone.info` | 8216 | BasicTone 参数块 |
| `basictone.vig.table` | **884** | 13×17×4 B，与 `VigTableHeight/Width` 一致 |
| `local.uhdr.gainmap.info` | **80** | 20×f32 |
| `local.uhdr.gainmap.data` | 151463 | 增益映射 JPEG |
| `hdr.transform.data` | 4220 | HDR 变换参数 |
| `src.image` | 2302904 | 源图（JPEG） |
| `filter.info` | 140 | 滤镜 |
| `master.mode.preset.info` | 496 | 大师预设 |
| `private.emptyspace` | 4 | 占位 |
| `watermark.{color,device,master.params,params}` | 72/80/14185/63 | 水印 |

对照结论：

1. 固件 `setTag("jxrs")` ↔ 文件 footer `jxrs` 已实测
2. `SimTool_*.ini` 的 13×17 ↔ `basictone.vig.table` 884 B 已实测
3. `GainmapMetadata`/20 f32 ↔ `local.uhdr.gainmap.info` 80 B 已实测
4. `Storage.O()` 的 39 条 entry ↔ 样张中实际出现的子集 已实测（按需裁剪）

---

## 8. 复核清单（建议按序做）

1. `python3 tools/research/oppo_payload_extract.py list <payload.bin>`，确认 54 个分区与 operation 类型分布。
2. `python3 tools/research/oppo_payload_extract.py extract <payload.bin> <out> my_product` + `fsck.erofs --extract`，核对 `OplusCamera.apk` 的 `versionName` 与 SHA-256。
3. jadx 打开 `in/r.java`，搜 `setExtensionData(`，逐条核 §4 的映射表。
4. `nm -DC odm/lib64/libAlgoProcess.so | grep APSUltraHdr`，确认增益映射函数存在。
5. 解 `odm/etc/camera/basictone/lmt/BaseLut` 大小 = 3,145,728。
6. 用 §7 的 python 片段解析任一样张尾部，确认 footer 与 entry 尺寸。样张需自备（不入库）。
