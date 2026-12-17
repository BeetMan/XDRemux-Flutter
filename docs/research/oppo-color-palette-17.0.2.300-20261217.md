# PKJ110 ColorOS 17.0.2.300 调色盘（Palette / Color Palette）反向研究

> 固件：`PKJ110_17.0.2.300(CN01)_PKJ110_11.F.31_2310_202612080031.zip`
> 基线：`17.0.1.201`；日期：2026-12-17。
> 方法：解包相机/图库 APK、`com.oplus.camera.unit.sdk.jar`、ODM 算法库与配置，对新旧文件做哈希差分、jadx 反编译、`nm`/`strings`/资源解析。**全部为固件静态分析，无真机交互、无 17.0.2.300 调色盘样张**；实测/推断分别标注。
> 配套：封装层与加密掩膜总览见 `oppo-camera-pipeline-17.0.2.300-20261217.md`。

## 0. 一页结论

1. 新固件给 PKJ110 的调色盘不是单一开关，而是四处一起到位：**新 BasicTone 带遮罩 GPU 渲染**、**Palette LUT 增强**、**应用内完整交互面板**、**按风格调过的调色盘色板数据**。用户能直接操作的是四个量：**影调 Tone（−100…100，默认 0）、饱和度 Saturation（−100…100，默认 0）、风格强度 / 滤镜强度（0…100，默认 100）、柔光类型（默认无）**；另有重置、人像保护/人像遮罩参与渲染。
2. **旧固件已有大量预埋实现**：相机 OCS 的 `PaletteProcessUnit`、布局 `palette_filter_root.xml`、色板视图、`libPalette-Jni.so` 及 APS 内大量 `[palette]` 日志在旧包已存在。用户观察到本版才给本机型开放是产品层事实；静态可见本版实际补的是先前缺失的 **Palette 调色 LUT/INI、meishe `qing_tou.bin`/`hu_po.bin`、带 mask 的原生 BasicTone 代码，以及 SDK 里 15 项从占位改成真实调色盘配色的表**。不能简单说“旧固件完全没代码”。
3. **它不是简单换一张 LUT**。链路由 `PaletteProcessUnit` 调度：`CombineLut` 根据影调、饱和度、场景明暗统计和 SDR/HDR 标记生成适合当前照片的自适应 3D LUT → BasicTone 阶段用该 LUT 重做 SDR/HDR 基准（可选人像遮罩权重）→ 如选中了非默认风格且强度/柔光有效，再走 Meishe 滤镜阶段上该风格的 LUT；HDR 有 P010 / gain map / HardwareBuffer 通路，并可回退 SDR。
4. **成片信号保存在 `filter.info`**：`isPalette`、`paletteAlgoUsed`、`portraitMaskUsed`、`filterTone`、`filterSaturation`、`filterIntensity`、`captureMode`、场景亮度/色温/lux 等。新原生日志显示先写 `isPalette=1, paletteAlgoUsed=0` 骨架，Palette 成功才置 `paletteAlgoUsed=1`，失败会降级为 0。新版相册以 `filter.info >= 5.2` + `portraitMaskUsed != 0` 读取新的 `portrait_mask_jpeg_crypt` 私尾条目以继续编辑。
5. **对 XDRemux 的核心含义**：调色已经烘焙进主图/增益图，普通转封装不必复刻 GPU 渲染；但必须保留 `filter.info` 等尾条目才能让 OPPO 相册识别和再编辑，保留/清除人像遮罩要按人像策略处理。不要把新表里的 gradient 配色误当成真实现的数学公式——那套表首先服务调色盘 UI 的主题渐变；真正的图像算法在原生 APS/CombineLut/BasicTone 中。

---

## 1. 入口、界面与交互

### 1.1 定位

- UI 实现位于相机 APK 的 `com.oplus.camera.feature.filter.view.FilterEffectMenu`、`CameraPaletteFilterCOUISeekbar` 与 OCS 的 `com.oplus.ocs.camera.ipuapi.process.filter.palette.PalettePanelView`。
- 资源：`res/layout/palette_filter_root.xml`、`palette_value_panel.xml`、`palette_value_panel_multi_language.xml`、`res/drawable/filter_palette.xml`、`res/color/palette_button_text_color_selector.xml`。图标是带中央十字和小方格的取色盘；同一套资源旧包已有。
- 相机代码里的功能键/配置名（字符串实证）：`com.oplus.feature.color.palette.support`、`com.oplus.palette.capture.enable`（`CameraParameter.KEY_PALETTE_CAPTURE_ENABLE`）、`key_support_palette`、`open_palette`（启动 Intent extra）、`pref_palette_filter_menu`、日志标签 `applyPaletteCaptureEnable`、`createPaletteMenu, palette only, no GL scroll bar`、`showPaletteFilterPanel`、`PaletteScreenOff`。“支持”布尔值最终由私有配置 `odm/etc/camera/config/oplus_camera_config` 等决定，未解出暗文里的单个位，不能声称具体由哪条键打开。

### 1.2 用户看到的控件

`palette_filter_root.xml` + `palette_value_panel*.xml` + `FilterEffectMenu`：

| 控件 | 代码/资源证据 | 行为 |
|---|---|---|
| 调色盘面板（影调×饱和度） | `PalettePanelView.GRID=11`、中心 `GRID_CENTER=5`、`TONE_SATURATION_MIN=-100/MAX=100` | 二维取色网格上拖动十字；x 归一化映射饱和度，y 映射影调。`dispatchToneSaturationFromPosition`：`sat = round((x-centerX)/halfSpan*100)`，`tone = round(-(y-centerY)/halfSpan*100)`（屏幕 y 向下，所以上移提高影调）。松手/移动包含镜片放大、拖尾、回弹动画，并回调 `OnToneSaturationChangeListener`。 |
| 影调 | `palette_tone_title` → `@string/tone`；中文 `影调` | 整数 −100…100，默认 0。写回 `filter.info.filterTone`。可理解为整体明暗/反差走向的风格化调节，具体曲线由原生生成。 |
| 饱和度 | `palette_saturation_title` → `@string/camera_master_saturation`；中文 `饱和度` | 整数 −100…100，默认 0；`AndroidTestAdapter.getPaletteSaturation()` fallback 0。成片 `filter.info.filterSaturation` 是原生换算后的浮点（旧 Find X10 实拍见 1.00/1.47/1.83，说明不是把 UI 整数直接写入）。 |
| 风格强度 / 滤镜强度 | `CameraPaletteFilterCOUISeekbar`，`setMin(0);setMax(100);` 默认 100；值面板标签 `@string/camera_master_style_intensity`=`风格强度` | 控制第二段解 Photographic Filter/Meishe 滤镜的混合强度；`PaletteFilterPreviewStage.needsFilterStage` 要求 `filterId != "default"` 且 `intensity>0` 或柔光有效。写入 `filter.info.filterIntensity`，原生参数 `PALETTE_FILTER_INTENSITY`。 |
| 柔光 | `palette_soft_light_button`/`palette_filter_soft_light_value`，标签 `柔光`，默认 `palette_filter_soft_light_default="无"`；`SoftLightMapping` 的 UI 档 | 选择柔光效果/强弱；参数 `PALETTE_SOFT_LIGHT`，进入第二段滤镜时传给 `SOFT_LIGHT_TYPE`。共享相机的柔光体系，不等同于独立叠加高斯模糊。 |
| 重置 | `palette_reset_button` → `@drawable/icon_reset_common`，`@string/reset` | 清回调色盘调整/复位控制。对应自动化接口可分别设 tone/saturation/intensity 回默认。 |
| 数值滚动显示 | `PaletteRollingNumView` D0/E0/F0；布局有普通与多语言两版 | 显示影调、饱和度、风格强度滚动数字，柔光显示文字。 |

风格强度条不是普通白色：`CameraPaletteFilterCOUISeekbar.o(filterId, ...)` 调 `PaletteSeekbarColors.get(filterId)` 取该风格的 2–4 个 ARGB 渐变色；没有专属项时用 `default`。面板底色/强调色则由 `PaletteColors.get(filterId)` → `PaletteColorRecipe` → `PalettePanelView.setColorRecipe/animateRecipeTransition` 控制，过渡动画 300 ms。**这些颜色描述 UI 的视觉风格，Android 层只把它们交给绘制 Paint/Shader，没有传给原生调色算法。**

### 1.3 自动化/测试接口（证实范围与默认值）

`com.oplus.camera.util.AndroidTestAdapter` 暴露：

- `get/setPaletteTone(int)`：setter clamp −100…100；
- `get/setPaletteSaturation(int)`：setter clamp −100…100；
- `get/setPaletteFilterIntensity(int)`：setter clamp 0…100；
- getter fallback 分别为 tone 0、saturation 0、intensity 100；setter 同时更新 `PalettePanelView` 十字位置（tone,saturation）与上层的参数状态。这组自动化接口在旧包中也有，进一步说明应用外壳早已写好。

---

## 2. 端到端数据流

```
用户拖 PalettePanelView / 强度条 / 柔光
        │  OnToneSaturationChangeListener(tone, saturation)
        ▼
Camera filter UI（FilterEffectMenu、CameraPaletteFilterCOUISeekbar）
        │  应用侧 session / preview 参数
        ▼
OCS IPU API: PaletteProcessUnit  (com.oplus.ocs.camera.ipuapi.process.palette)
  ├─ init(PaletteInitParameter, origin Bitmap) → PaletteProcessUnitSDK.init
  ├─ processLut(tone,saturation,avgLuma,brightLuma,darkLuma,isHdr)
  │      └─ CombineLutProcessUnitSDK.init/processV3 → libCombineLut.so
  └─ processImage(PaletteProcessParameter)
         └─ native algo "aps_algo_color_palette" / mode "color_palette"
              ├─ ① BasicTone/Palette 阶段（调色盘调色 + 可选人像权重）
              └─ ② 可选 Meishe Filter 阶段（选中的风格 LUT × 强度 / 柔光）
        │
        ▼
libAlgoProcess.so  (APS capture / disk finalize)
        │  写 filter.info、可选 portrait_mask_jpeg_crypt、仍按原路径写 gainmap/主图
        ▼
OplusHeifWriter / JPEG 写出 → 相册按 filter.info 识别 Palette，解密人像 mask 供再编辑
```

说明：`PaletteProcessUnit` 的部分调用者在相机 APK 里被 R8 混淆、部分链路由 SDK JAR/APS 内部衔接；上图的接口/参数/日志均直接来自新固件代码，「哪一段固定由哪个混淆类调用」未完全还原。

### 2.1 PaletteProcessUnit 的参数面（Java API，实测类签名）

`PaletteProcessParameter.Builder` 可设置：

- 业务：`cameraMode`（必填）、`filterId`（默认 `"default"`）、`tone`、`saturation`、`filterIntensity`（默认 100）、`softLight`、`runFilterStage`（默认 true）、`processType`。
- 输入：SDR `Bitmap`；HDR `isHdr + hdrTransformData` + 带 gainmap 的 Bitmap 或纹理/gain 纹理；P010/HardwareBuffer 路径。
- 人像：`portraitMask Bitmap` 或预上传的 mask texture + 宽高。
- 环境：`sceneLux`、`sceneCct`、`sceneAvgLuma`、`sceneBrightLuma`、`sceneDarkLuma`、`colorTemperature`。
- HDR 输出：`outputTexture/outputGainTexture/textureFormat/previewWidth/Height`、`uhdrMinBoost/uhdrMaxBoost/uhdrDisplayRatio`、`returnStageBitmaps`、`runFilterStage`。
- `processType`：1=处理图，2=取可用滤镜列表，3=查询初始化，4=释放。`PaletteFilterItem` 字段有 `filterId/filterNameResId/cameraMode/defaultTone/defaultSaturation/defaultFilterIntensity/defaultSoftLight`，表示每种风格有默认调色盘起点；`PaletteFilterListProvider` 读 assets `palette/palette_filter_list.xml`，**本机相机 APK 没打包该 XML**，所以这条可选列表路径为空/未启用，不能从它导出机型默认值。

`PaletteProcessUnit.processLut(i10,i11,f10,f11,f12,z)` 调 `CombineLutSDK.process(0,0,saturation,tone,avgLuma,brightLuma,darkLuma,params,outSize)`，其中 `params[5]="1"`（palette enable）、`params[6]=isHdr?"1":"0"`，日志打印 `processLut X, tone..., saturation..., avgLuma..., brightLuma..., darkLuma..., isHdr..., lutSize..., lut: true/false`。固定初始化参数：LMT `/odm/etc/camera/basictone/lmt`、ODT `/odm/etc/camera/basictone/odt`、setting `.../setting`、palette `.../basictone/palette`、combineType=1、camMode=2（Photo），返回的是 `float[]` LUT。

`resolveEffectiveHdr` 很保守：非 gallery texture 路径时必须有未回收带 gainmap 的 Bitmap 且有非空 `hdrTransformData`，否则日志 `downgrade SDR`；gallery texture 路径要求 input gain texture 等。说明 Palette 不是简单给 UHDR JPEG 叠色，HDR 下会维护显影/增益关系并可降级。

### 2.2 SDK 内部两阶段（`com.oplus.camera.unit.sdk.jar` 的 `com.oplus.ocs.camera.ipusdk...`）

`PaletteProcessUnitSDK` 使用算法名 `aps_algo_color_palette`、模式名 `color_palette`。`processImage` 分派 bitmap 或 GL texture；主要日志与分支：

- `[palette] [pipeline] dispatch use_gl=... force_sdr=... galleryIn=... galleryOut=... hdrPath=... inputMode=...`
- 纹理：`PaletteP010BufferPool`/`PaletteP010GlConverter`/`Exporter`/`PaletteUhdrP010Bridge`/`PaletteGlTextureBridge`；支持 `AHardwareBuffer`、`RGBA1010102`、`P010`、共享 EGLContext。`gpuOnlyEnforced` 默认 true，P010 bridge 失败会 fail 而不是静默 CPU。
- 位图：`processBitmapPipeline → runBasicToneStage → completeAfterBasicTone`。
- 完成后若 `runFilterStage=true` 且 `PaletteFilterPreviewStage.needsFilterStage`，创建 `FilterProcessUnitSDK`，设 vendorName=2、processType=1、isImageMode=true、filterType=选中风格、captureMode、intensity、colorTemperature、softLightType、textureFormat 等，用 Meishe/风格滤镜在 GL 纹理上执行第二阶段；否则 `finishWithoutFilterStage`。
- 原生接口也可能是从 gallery texture 读回、输出至 gallery texture/gain texture，说明同一 SDK 被设计为 **Gallery 对已拍摄的 Palette 成片做非破坏再编辑**；这解释了为何成片尾部必须保存原始参数及人像 mask。

这些 SDK 类本身新旧相同（20 个 Palette 相关类里只有两个颜色表改变，见 §4），所以它不是本版独有；本版是把后端资源/路径补齐后让该链路真正用于 PKJ110。

---

## 3. 原生调色机制

### 3.1 自适应 LUT 与场景统计

新 `libCombineLut.so` 新增/变化的实现与日志（与旧版的差异见主报告）：

- 新符号 `Param_BasicTone_CPU::ClassicLutMalloc()`、路径 `%s/LMTClassicLut`；新版本串 `LibVersion:2026-09-30 14-00`（旧 `2025-10-15 10-00`）。新 `CombineLut_Initialize` 接受 palette 路径，日志 `m_LMTPath`、`m_ODTPath`、`m_PalettePath`、`m_SetPath`、`m_iClassicFlag`。
- 旧版已有 `BasicTonePaletteMalloc/ProcessNext`、`PaletteSCLutNum/PaletteSCSize`、`SCLutMallocPalette`、`fuseSCLut`、`loadLutPalette`；新版明确补了 classic LMT 分配、`only palette for global tone!`、SC 文件读取校验。
- 生成过程日志：`iSaturation,iContrast: %d_%d`、`fAvgLuma,fBrightLuma,fDarkLuma,iLumaRatio:%f_%f_%f_%d`、`after smooth iAvgLuma...`、`LMT or SCLut Changed!,need merge!`、`SCLut Changed!, need fuseSCLut`、`Palette mode!`、`Palette process success!`。

据 API 入参与日志可判定：**调色盘不是把“影调/饱和度”直接线性乘 RGB**。`CombineLut` 把用户 tone/saturation 与实时场景的暗部/平均/亮部亮度统计送入组合器，对 LMT/SC 曲线做平滑、融合得到动态 LUT；`isHdr` 决定用哪套 palette LUT 路径。具体 float 混合公式/每项系数没有逐指令恢复，不能从日志反推出闭式公式。

### 3.2 新 `libBasicTonePhoto.so` 的实际改动

旧 538,400 B → 新 591,520 B（+53,120）。新增定义动态符号（节选）：

```
BasicTone::PaletteSCLutMalloc()
BasicTone::PaletteSCLutFrameMalloc()
BasicTone_OGL::loadLut(CamMode, char const*, bool)
BasicTone_OGL::preparePortraitMask(ProcessParam*)
BasicTone_OGL::process_CPU/processCore_CPU/processCoreTexture/process_with_texture(...)
BasicTone_OGL::processTextureCore(...)
BasicTone::process_with_texture(...)
BasicToneRender::process_mask(...)
Map3dlut_8u_nv21_with_mask / Map3dlut_hbv16_rgb_with_mask / Map3dlut_10u_rgb_with_mask
```

新内嵌 GLSL 关键片段（字符串直接取出）：

```glsl
float maskWeight = texture(portraitMaskTexture, coord).r;
return clamp(maskWeight, 0.0, 1.0);
// weight = 1.0 - mask * (1.0 - portraitWeight)
// result = src + weight * (lut - src)
dstYuv = applyPortraitMask(dstYuv, lutResult, v_texCoord);
```

即先得到 3D LUT 结果，再按 `portraitMaskTexture` 的空间权重在原始像素与 LUT 像素间混合；`maskEnabled=0` 时不做遮罩。日志还列出 `maskWidth/maskHeight/portraitWeight`、`[MASK_DEBUG]`、`BasicTone_OGL::CPU 3DLut mask=..., weight=..., maskSize=...`。CPU 路径也新增 8-bit NV21/HBV16 RGBA/10-bit RGB 带 mask 的映射入口。

系统属性/日志名 `com.oplus.color.palette.portrait.lut.weight` 与符号 `getPalettePortraitLutWeight` 表明人像区域权重可配置；静态包没给该属性实际运行时值，不能报具体数值。**人像遮罩用于空间上调节 LUT 强度，不是磨皮或贴纸。** 原生还打印 `enable_segmask`、`faceCount`、`seg=WxH`、`force_use_portrait_mask` 等，分割图来源是相机人像分割；`PaletteProcessUnitSDK.scalePortraitMaskToQuarterSource/convertPortraitMaskToAlpha8` 处理传入 mask。最终是否写 `portraitMaskUsed=1` 取决于该次渲染实际用了 mask。

`libAlgoInterface.so` 中新对应日志：`basicToneRegisterV1/basicToneProcessV1`、`[palette][basic_tone] enable_segmask=1`、`[palette][texture] ... portraitMask... weight`、`[palette][ipu] portrait mask ALPHA_8 ... hold lock through basicToneProcess`、`[palette][meishe] version=... isPalette=... paletteAlgoUsed=... tone=... captureMode=... filterType=...`。其中相当多 Palette/Meishe 代码旧版已有，新版补的是 mask GPU/纹理路径和收尾；不能把全部算法都算成新二进制新增。

### 3.3 本版实际随包的 Palette 资源（旧包没有）

`odm/etc/camera/basictone/` 新增：

| 资源 | 数量/大小 | 事实 |
|---|---|---|
| `palette/SDR/SC16Lut0..8`、`palette/HDR/SC16Lut0..8` | 18 个文件各 49,152 B | `16³×3×f32`；`SDR/N` 与 `HDR/N` 字节相同（9 份唯一数据），但都不等于旧 `lmt/SC16Lut0..8`。数值全在 [0,1]，均值约 0.469–0.558，明显非恒等表。SHA-256 见 artifacts `palette-assets.tsv`。 |
| `setting/SimTool_Palette_Photo_Normal.ini`、`_Night.ini`、`_Portrait.ini` | 3×613 B，**三者内容完全相同** | `lut_size=16, SCLutNum=9, Sat=-100/0/100, Cont=-100/0/100`；`[switch] LMT=0 SC=1 CWCM=0 ODT=0 Vig=0 Merge=0`；`[forAppSwitch] LMT/SC/CWCM/ODT/...=1`。与旧普通照片 `SimTool_Photo_Normal.ini`（LMT=1, SC=0, 32³）是两条不同的初始基准路径。 |
| `setting/SimTool_Preview_Palette_Normal.ini` | 121 B | 只有 `[platform] forUltra=1 mergeSize=64` 与 `[PaletteSCLut] lut_size=16 SCLutNum=9 Sat/Cont=-100/0/100`。旧 `libCombineLut` 字串早已期待这个文件名，新包才带上实际文件。 |
| `meishe_lut/qing_tou.bin`、`hu_po.bin` | 各 824,183 B | 新滤镜 LUT，对应 SDK `STYLE_FILTER_TYPE_QING_TOU/HU_PO`；旧 PKJ110 `meishe_lut` 111 项里没有，现 113 项。旧 Find X10 外部样张曾出现二者。 |

新 `libPalette-Jni.so` 仅 +32 B、2245 个定义符号集合不变，主要可读变化为构建路径；不要把算法突破归给它。真正后端数据变化在 `libBasicTonePhoto` + `libCombineLut` + 原生 APS 配置/代码组合。

---

## 4. `com.oplus.camera.unit.sdk.jar`：15 条滤镜配方从占位变真实

此系统 JAR 只有 `classes.dex`，旧 5,353,636 B → 新 5,359,012 B（JAR 5,353,759→5,359,135 B）。解出后发现 `com.oplus.ocs.camera.ipusdk.processunit.filter.palette.PaletteColorTable` 与 `PaletteSeekbarColorTable` 改变；其余 18 个 Palette 相关类 decompile 内容一致。

### 4.1 数据结构

`PaletteColorRecipe` / `PaletteColorRow`：

- `secondary[]`、`emphasis[]`、可选 `emphasisOne[]`、`emphasisTwo[]`：ARGB 颜色（每段 2–4 个 stop），配归一化 positions 0..1（缺省：2 stop 无 positions；3 stop 默认 0,0.43,1；4 stop 默认 0,0.35,0.76,1）；每种颜色段还带方向枚举 0…6（top→bottom、left→right、left-bottom、bottom-right、center-top-right、center-bottom、half-left-top）。
- 整数是 Android ARGB，例如 `-16777215` 为不透明白；有些 stop alpha=0 或半透明用于淡出。
- `PaletteSeekbarColorRecipe.gradientColors[]` 2–4 色，用于强度条渐变。

在 `PalettePanelView.applyPaintShaders/buildDirectionalGradient` 中它们成为 `LinearGradient` 对应四种 Paint；`PaletteColors.get(filterId)` 只是取表。**没有证据表明原生 LUT 曲线用到了这些 sRGB/ARGB stop；Native 接收的是 filterId 和图像算法参数，LUT 像素来自 `palette/SC16Lut*` 与算法。** 因此本节说明“哪些风格被配置为 Palette 且长什么样”，不冒充像素数学。

### 4.2 有效映射的净变化（解析 static init 顺序与覆盖后）

- 可查询键总数 old/new 都是 **124**，没有新增/删除风格名。
- 旧：**39** 个为逐一配置的真实 recipe；71 个是通用 `PLACEHOLDER_RECIPE`（白/半透明棕的通用占位）。
- 新：**53** 个真实 recipe；71 个仍占位。
- 净变化：**14 个 placeholder → 定制 recipe，另有 `vivid-warm.cube.rgb.bin` 从旧实际配方重调为新配方**。
- 对应 `PaletteSeekbarColorTable` 同样是这 15 个键由旧的 `RECIPE_NONE` 默认渐变（`#312F2D→#A2988F`）换成专属渐变。其他键没变。

| 新包内部归属 | 滤镜 ID（即 `filterId` / 成片 `filterType`） | 旧 → 新 |
|---|---|---|
| Night | `oplus-black-gold.cube.rgb.bin`、`oplus-cyberpunk.cube.rgb.bin`、`oplus-nightcity.cube.rgb.bin`、`oplus-yellow-blue.cube.rgb.bin` | placeholder → 定制 |
| Basic | `mono.cube.rgb.bin` | placeholder → 定制 |
| Basic | `vivid-warm.cube.rgb.bin` | 旧真实配方 → 新配方（重调） |
| Realme 表段 | `tone-of-light.cube.rgb.bin`、`city.cube.rgb.bin`、`mountains.cube.rgb.bin`、`island.cube.rgb.bin` | placeholder → 定制 |
| Style | `cyberpunk-kitsch-3.1.CUBE.rgb.bin`、`jzk-movie.cube.rgb.bin`、`kodak.cube.rgb.bin`、`morandi.cube.rgb.bin` | placeholder → 定制 |
| Vibe | `vibe.rgba.bin` | placeholder → 定制 |

“Realme/Style/…”只是 SDK `PaletteColorTable.addXxxRecipes` 的方法归属，不等于最终相机菜单分类；实际哪些模式显示由相机配置决定。

### 4.3 新配色举例（ARGB；完整 15 项见 artifacts）

- `tone-of-light` 影调风格：secondary `#80D7DAD3→#00C7C1C4`（pos0→0.47，方向 left-bottom）；emphasis `#B83D85AB→#F5D09668`（0→1，bottom-right）——偏青紫到暖金的明暗染色。
- `city`：同基础 secondary；emphasis `#ADD99163→#F564A0C4`（pos0.13→1，bottom-right）。
- `mountains`：同基础 secondary；emphasis `#B8E0BB83→#F584D6A1`（pos0.13→1，bottom-right）——绿意更重。
- `island`：secondary `#66C1C3C7→#00C7C1C4`（0→0.47，left-bottom）；emphasis `#005AA0CD→#B85AA0CD→#F569C7C9`（0,0.52,1）——蓝青海岛色。
- `oplus-black-gold`：secondary 两个透明黑 `#00000000`；emphasis `#FFFF9E00→#FFEDBE3A`（橙金→暖黄），是明显黑金目标。
- `oplus-nightcity`：secondary `#FF7CD2A5→#FF23D7F7`（青绿→青蓝，top→bottom）；emphasis `#00B8C4B2→#00B8C4B2→#FFCDE3D0`（回升的浅青）；emphasisOne `#0075D9A7→…→#FF75D9A7`；emphasisTwo 方向 center-bottom，叠色更复杂。
- `oplus-cyberpunk`：secondary `#FFD25FA4→#FF0FFFF8`（粉紫→青）；emphasis 青绿/透明粉；额外一层紫粉强调，对应赛博霓虹。
- `oplus-yellow-blue`：secondary `#FFF6E78B→#FF889FFF`（暖黄→蓝紫，top→bottom）；emphasis `#00BFB157→#00BFB157→#FFF7E362`；emphasisOne `#00DFDAC0→…→#FFF3EDD0`——典型青橙/黄蓝对撞。
- `jzk-movie`：secondary `#99DBD7D1→#00DBD7D1`（0→0.44，left-bottom）；emphasis `#FF1BB8C3→#FFD1AA86`（pos0.06→0.81，bottom-right）——青蓝与暖肤色。
- `vivid-warm` 新：secondary `#FFD1AB80→#FFD1AB80→#FFE3C15C`（pos1→0.78→0，top→bottom）；emphasis `#00C1B19A→#00C1B19A→#FFBAA68B`（1→0.5→0，left-bottom）——从冷蓝旧配方（`#005733CE→#FF41A4D2`）明显改为暖沙金。
- `vibe`、`kodak`、`morandi`、`cyberpunk-kitsch`、`mono` 的新 ARGB 与方向同样已完整解码；`mono` secondary 全透明、emphasis灰阶 `#FF5C5C5C→#FF5C5C5C→#4CFFFFFF` 对应黑白风格。

各滤镜的强度条新渐变（旧全为 `RECIPE_NONE`）：

| filterId | 新 gradient |
|---|---|
| `vivid-warm.cube.rgb.bin` | `#848484, #C7B682, #DCBA95` |
| `mono.cube.rgb.bin` | `#000000, #A7A7A7` |
| `oplus-black-gold.cube.rgb.bin` | `#848484, #A57933, #EFC344` |
| `oplus-cyberpunk.cube.rgb.bin` | `#848484, #46B5BC, #FF62C0` |
| `oplus-nightcity.cube.rgb.bin` | `#848484, #6DB2B6, #79EEB4` |
| `oplus-yellow-blue.cube.rgb.bin` | `#848484, #8D98B6, #EEDB65` |
| `tone-of-light.cube.rgb.bin` | `#848484, #7EA1B5, #DAA96C` |
| `city.cube.rgb.bin` | `#848484, #CD997A, #6394B1` |
| `mountains.cube.rgb.bin` | `#848484, #CFAF7E, #7EC395` |
| `island.cube.rgb.bin` | `#848484, #699EC0, #64B6B9` |
| `cyberpunk-kitsch-3.1.CUBE.rgb.bin` | `#848484, #B4AE92, #E395BC` |
| `jzk-movie.cube.rgb.bin` | `#E6848484, #E6669899, #E6E0B185` |
| `kodak.cube.rgb.bin` | `#848484, #A3CDB2, #F5A78D` |
| `morandi.cube.rgb.bin` | `#848484, #63716E, #60A2A2` |
| `vibe.rgba.bin` | `#E6848484, #E665A25D, #E6D7AB67` |

源码级证据：新 JAR 反编译在 `work-17.0.2.300/decomp/ipusdk/src/sources/...`，旧对照在 `.../decomp/ipusdk-old/src/...`；净变化机器表 `research-artifacts/.../palette-recipes-parsed.json`，可读解码 `palette-changed-recipes.txt`，原始表 diff `palette-sdk-tables.diff`。

---

## 5. 成片落盘：新机能被相册识别/重编辑的证据

### 5.1 `filter.info`

旧实测（Find X10 Palette 样张，并非本新固件）已见 version 5.1 / 228 B：`filterType=qing_tou.bin` 或 `hu_po.bin`、`isPalette=1`、`paletteAlgoUsed=1`、`portraitMaskUsed=0`、`tone=89/38/0`、`filterIntensity=100`、`filterSaturation=1.83/1.47/1.00`、`captureMode=common`，以及非零 avg/bright/dark luma。这是现在机制的可观察对照。

新固件原生：

- `libAlgoInterface` 有独立状态头文件字符串 `vendor/oplus/camera/aps_interface/source_code/algos/filter/PaletteFilterInfoState.h`，函数名 `seedPaletteFilterInfoSkeleton`、`updatePaletteBasicToneFilterInfoFlags`、`finalizePaletteFilterInfoBasicToneOnly`、`finalizePaletteFilterInfoForDisk`。
- 日志 `seed filterInfo v5 isPalette=1 paletteAlgoUsed=0 routing=%s srcOrientation=%d`；成功后 `[palette][disk] filterInfo paletteAlgoUsed=1 filterTone=%d scene avg=... bright=... dark=... lux=... cct=...`；APS 端 `[palette][disk] palette capture ok paletteAlgoUsed=1 routing=... tone=...` / `degrade paletteAlgoUsed=0`。
- `libAlgoProcess` 落盘日志：`[disk] filter.info attached size=%zu isPalette=%d paletteAlgoUsed=%d portraitMaskUsed=%d version=%.1f`；`[palette] portrait_mask_jpeg encoded size:... version:...` → XOR → `[disk] portrait_mask_jpeg_crypt attached size=... portraitMaskUsed=... version=...`。
- 新相册 17.31.12 `k6n/g4n` 解析的 19 字段结构到 5.2 没变；`gan.d/fh80/hwb0` 按 version `<5.2` 用 `portrait_mask_jpeg`、`>=5.2 && portraitMaskUsed==1` 用 `portrait_mask_jpeg_crypt`。解密后是 JPEG；保存重编辑信息时原样保留该顶层扩展键。

因此调色盘成片的合理期待是：`filter.info` version 到 **5.2**，`isPalette=1`，算法成功则 `paletteAlgoUsed=1`；用了人像保护则 `portraitMaskUsed=1` 并伴随加密 mask 条目。**没有新版本真机样张，以上输出组合是生产者/消费者代码与旧5.1实测推断，不是对实际文件的断言。**

### 5.2 对 XDRemux 的影响与已做处理

1. **主图/HDR 像素已是 Palette 渲染结果**，普通 HDR remux 不需在 Rust 里实现 GPU LUT；也不能把同一 `filter.info` 套到已经再次调色的派生图上重复渲染。现有 OPPO 输出走原尾透传，方向正确。
2. **再编辑能力依赖原尾**：保留模式要原样带走 `filter.info`、`src.image`、`hdr.transform.data`、`src.local.hdr.linear.mask` 等；若剥离/改写显示配方，必须按现有 display-adjustment neutralization 处理，不能只把 `filter.info` 改名后以为什么都没改。
3. **人像 mask 策略已修**：`PORTRAIT_EDITING_ENTRY_NAMES` 现包含 `portrait_mask_jpeg` 与 `portrait_mask_jpeg_crypt`。`Preserve` 保留供 OPPO 图库重编辑；显式去人像策略会删除二者。它只是 XOR 混淆，不能当匿名/加密保护。
4. **详情显示可扩展但未擅改 UI**：当前 `oppo_details::filter_info` 报 `version, intensity, palette, tone, captureMode...`，**不报** `paletteAlgoUsed`、`portraitMaskUsed`、`softLightType` 等。新固件让 `isPalette=1 && paletteAlgoUsed=0`（降级/未真正应用）更有区分意义；若界面要加“调色盘生效/未生效/P3”宜报告这两个，但现有解析继续兼容 5.2。本轮未改 UI 字段，以免无真样张时设计过拟合。

---

## 6. 尚未解决的问题

| 状态 | 问题 | 建议验证 |
|---|---|---|
| 未实测 | 新 PKJ110 实际哪些拍摄模式/滤镜显示调色盘、默认进哪个风格 | 真机抓界面/过滤配置，或用 `open_palette` Intent 与 `KEY_PALETTE_FILTER_MENU` 状态日志 |
| 未实测 | 新样张 `filter.info.version` 是否对普通模式=5.2、不启人像是否 `portraitMaskUsed=0` 且无 crypt 条目 | 拍 Normal/Night/Portrait×开启/关闭调色盘，解析前后字段与尾部名字 |
| 未完全逆向 | `CombineLut` tone/saturation→输出 LUT 的逐步数值公式与 `ClassicLut` 何时选用 | 需动态调用 `CombineLut_Process` 或逐指令恢复；仅静态类型/日志不足以复刻像素级调色 |
| 未完全逆向 | Native `[palette][meishe]` 对每个 filterId 选择哪个 LUT/色温/强度映射；新 `hu_po/qing_tou` 的帧类型（R/B exchange 等） | 新样张与 LUT 文件头、开关不同风格对照 |
| 未实测 | `portraitMaskUsed` 何时置1（主人像/多人/前后摄/仅某模式）、`portrait.lut.weight` 真机值、mask极性 | 有真样张后反解 JPEG 灰度与成片区域差异 |
| 未确定 | `com.oplus.feature.color.palette.support`/aps config 暗文旧值→新值如何变化 | 需运行时读 CameraConfig/解开私有配置，当前只能据用户观察确认本版开放 |

---

## 7. 证据索引

| 结论 | 位置/命令线索 |
|---|---|
| UI 标签与默认值 | 新相机 `apktool_camera/res/layout/palette_*.xml`、`res/values*/strings.xml`；`FilterEffectMenu`、`CameraPaletteFilterCOUISeekbar`、`PalettePanelView` |
| 调色盘参数/默认/限幅 | 新相机反编译 `.../AndroidTestAdapter.java` 的 `get/setPalette*`、`PaletteProcessParameter.java`、`PalettePanelView.java` 的 `dispatchToneSaturationFromPosition` |
| SDK 流程 | 新固件 `my_product/product_overlay/framework/com.oplus.camera.unit.sdk.jar` → `decomp/ipusdk/src`；对照 `decomp/ipusdk-old/src`；`PaletteProcessUnitSDK`、`PaletteFilterPreviewStage`、`CombineLutProcessUnitSDK` |
| 15 个调色盘配方变化 | SDK JAR 的 `PaletteColorTable.java`、`PaletteSeekbarColorTable.java`；artifacts `palette-sdk-tables.diff`、`palette-changed-recipes.txt`、`palette-recipes-parsed.json` |
| 新 LUT/INI | 新 `odm/etc/camera/basictone/{palette,setting/SimTool_Palette*,setting/SimTool_Preview_Palette_Normal.ini}`、`meishe_lut/{hu_po,qing_tou}.bin`；artifacts `palette-assets.tsv` |
| 原生 masked BasicTone | 新 `odm/lib64/libBasicTonePhoto.so` 动态符号/GLSL/日志；artifacts `strings/libBasicTonePhoto.so.{old,new}.strings`、`symbols/...` |
| 自适应组合 LUT | 新 `my_product/lib64/libCombineLut.so`；artifacts `strings/libCombineLut.so.{old,new}.strings` |
| Palette 原生路由与 filter.info | 新 `odm/lib64/libAlgoInterface.so`、`odm/lib64/libAlgoProcess.so` 的 Palette 日志；artifacts `strings/libAlgo*.so.{old,new}.strings` |
| 成片再编辑 mask | 新相册 `decomp/gallery17/sources/com/oplus/aiunit/vision/{gan,fh80,hwb0,g4n,k6n,i6n}.java`；详见 `oppo-camera-pipeline-17.0.2.300-20261217.md` §3 |

复跑：见前一份主报告的 §7；额外反编译 SDK JAR：

```bash
NEW=/Volumes/MacData/ColorOS/firmware/work-17.0.2.300
jadx -d "$NEW/decomp/ipusdk/src" --no-res --no-imports \
  "$NEW/root/my_product/product_overlay/framework/com.oplus.camera.unit.sdk.jar"
unzip -p /Volumes/MacData/ColorOS/firmware/work/root-full/my_product/product_overlay/framework/com.oplus.camera.unit.sdk.jar classes.dex \
  > "$NEW/decomp/ipusdk-old/classes.dex"
jadx -d "$NEW/decomp/ipusdk-old/src" --no-res --no-imports "$NEW/decomp/ipusdk-old/classes.dex"
```

反编译有少量失败类（相机 jadx 140 个、SDK 4 个），本报告所有关键结论均交叉到至少两类直接证据（资源/符号/可读代码/日志格式串）；没有把反编译失败的方法名当作确定行为。
