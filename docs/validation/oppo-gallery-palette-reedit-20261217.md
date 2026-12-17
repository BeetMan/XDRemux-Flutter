# OPPO 图库调色盘再编辑一次真机验证（PKJ110 / 相册 17.31.12）

> 日期：2026-12-17 22:10–22:41；设备：PKJ110（Find X8 Ultra），ColorOS `17.0.2.300(CN01)`，相机 `7.006.430`，图库 `com.coloros.gallery3d` `17.31.12`（versionCode 17031012）。
> 操作：无线 ADB 自动点击/拖动 + `uiautomator dump` 读可见文字/坐标；对**研究副本**操作，原始成片不改。
> 证据目录：`research-artifacts/palette-p0-20261217/gallery/`。状态：编辑识别、滑块改值、保存新图、输出结构/字段、**解锁后重开读取97、二次改到55另存并重开读取55**均已完成；人像mask/柔光等未测见§4、§6。

## 1. 输入样本与防污染副本

- 真机原片 `IMG20261217213137.heic`（B4：Palette正样本）已在 P0 拉取：2,381,635 B，SHA-256 `76ac55037a0f24209a5035fa56330188e8cc49d1fa314c167c96e09de4b4f596`。
- `filter.info`（228 B，SHA-256 `9266f6d3896223cafc38c0dcdbf1998852ad56d654bfa3d19bf11a0707b8bc67`）：version 5.1，`qing_tou.bin`，tone100，sat2.0，intensity52，filterEnable1，isPalette1，paletteAlgoUsed1，portraitMaskUsed0。
- 在设备 DCIM/Camera 复制为 `PaletteResearch_B4_src.heic`（相同哈希）并触发媒体扫描，MediaStore `_id=1000061832`。之后所有编辑选“存为新图”。
- 22:21:43复查：原片和副本 SHA-256 仍为 `76ac…b4f596`，未被改写。

## 2. 实际界面流程（截图/uiautomator）

1. `am start -a android.intent.action.VIEW -d content://media/external/images/media/1000061832 -t image/heic -p com.coloros.gallery3d` 打开副本。详情页显示 **ProXDR** 徽标、拍摄地点/时间。`gallery/02-open-B4-copy.png`。
2. 点铅笔编辑（实测 raw 像素719,2963）→ `com.oplus.gallery.pictureeditorpage.PhotoEditorActivity`。底栏：AI编辑、裁剪旋转、调节、**风格**、水印、标记。`gallery/04-editor.png`。
3. 点底栏“风格”（raw 842,3013）→ 横向风格卡出现：**标准、清透、琥珀/原生质感、Portra 胶片、和光、800T胶片、霓虹…**；当前 **清透**卡片橙框选中，缩略图就是调色盘网格。`gallery/05-editor-style-tab.png`、`editor-ui-style.xml`。
4. 再点选中的“清透”卡（raw 720,2400）→ 打开调色盘再编辑面板。屏幕顶部恢复：
   **影调100、饱和度100、风格强度52、柔光无**，与成片 `filter.info` 完全一致；下方是重置、柔光、网格十字、强度滑条、取消/完成。`gallery/06-after-tap-selected-qingtou.png`、`editor-ui-selectedtap.xml`。
5. ADB 把强度滑块从 raw `(726,2820)` 拖到 `(870,2820)`（800ms）→ 可见值变为 **风格强度97**，其余仍100/100/无柔光。`gallery/07-after-intensity-gallery-drag.png`、`editor-ui-after-drag.xml`。
6. 点“完成”（raw 1280,2972）回到编辑主界面；点右上“保存”（raw1240,220）→ 弹“选择保存方式：覆盖原图 / 存为新图 / 取消”。`gallery/08-after-done.png`、`gallery/09-after-save-tap.png`、`ui-after-save.xml`。
7. 点 **存为新图**（raw720,2680），约数秒完成，返回图库查看页。设备产生：
   `/sdcard/DCIM/Camera/IMG_20261217_221539.jpg`
   拉取副本：`gallery/GalleryEdit_B4-int52-to97_IMG_20261217_221539.jpg`，2,366,882 B，SHA-256 `6cf756b3751b0eaa5a44b53721c9bd5b7ca88e60e324adc1688d7019223a09aa`（本地/设备一致）。`gallery/device-after-save.txt`、`device-hashes-after.txt`。

## 3. 保存输出实测

### 3.1 载体改变：HEIC → 标准 Ultra HDR JPEG

- 文件扩展 `.jpg`，实际 JPEG SOI FF D8；ExifTool：JPEG 3072×4096，Display P3 Gamut with sRGB Transfer。
- `XMP-hdrgm:Version=1.0`、`XMP-GContainer DirectoryItemSemantic="Primary, GainMap"`、`NumberOfImages=2`，MPF两图；内嵌 `GainMapImage` 518,716 B。即 Gallery 输出走标准 JPEG Ultra HDR 表示，不是原 HEIC/私有UHDR编码。
- 不含原HEIC的 `src.image`、`local.uhdr.gainmap.data`、`local.uhdr.gainmap.info`；不含 `filter.info` 之外的相机 `jxrs`尾。

### 3.2 新私有尾 `wtmk`（实测）

文件最后9字节 `00 77 74 6d 6b 2b 02 00 00` = `NUL + "wtmk" + u32 LE 555`。
manifest JSON位于EOF前546 B；`555 = 546 + 9`，这比原HEVC的 `jxrs` footer短标题一样是 9 B。payload自2360920连续到JSON起2366327，无间隙。manifest按名字典序，payload按生成物理顺序为：

| 顺序 | 条目 | 长度B | 实测内容 |
|---:|---|---:|---|
| 1 | `private.emptyspace` | 1 | `00`（不同于相机HEIC的4 B总长度项） |
| 2 | `hdr.transform.data` | 4300 | 保留变换数据（此格式下存在） |
| 3 | `edit.project.config` | 558 | NUL结尾JSON数组，见§3.3 |
| 4 | `edit.project.entity` | 179 | NUL结尾JSON：原文件/编辑文件子路径、`hasContentEdit=false` |
| 5 | `edit.project.save_option` | 60 | NUL结尾JSON：`sizeGradeValue=100,customLongSide=0,qualityValue=97` |
| 6 | `watermark.device` | 80 | 原设备水印块：前f32≈1.2、`"OPPO Find X8 Ultra"` NUL填充 |
| 7 | `image.quality.enhanced` | 1 | `00` |
| 8 | `filter.info` | 228 | 与编辑前B4逐字节相同，见§3.3 |

- 这是第一次在真机实测到 Palette 成片经系统图库再编辑后的最终输出；它使用 `wtmk` 尾而不是 `jxrs`。XDRemux 当前 Rust `container.rs` 只搜 `NUL+jxrs/jxrsq`，**若直接把该 Gallery输出当输入会被当普通无尾 OPPO 文件，属于待补产品兼容缺口**（本轮仅研究工具已扩展，未改产品解析）。
- 本样本来自**无人像**B4，mask=0；Gallery输出同样无mask条目。有Portrait mask时 `wtmk` 尾是否复制/重写明文/加密mask，本轮无法验证。

### 3.3 `filter.info`保留的是拍摄时基线；新编辑值在 `edit.project.config`

**`filter.info`未更新**：Gallery输出中的228 B与源B4的SHA-256完全相同（`9266f6d3…7b8bc67`）。例如源B4 `filterIntensity=52`，UI刚才实际拖到97，但输出 `filterIntensity` 仍是 **52**；tone100/sat2.0/qing_tou/paletteAlgoUsed1均原样保留。不能简单称其“元数据失效”：`edit.project.config` 明确记录了本次编辑参数：

```json
[{"effectName":"FilterEffect","arguments":{
  "paletteAlgoUsed":true,"portraitMaskUsed":false,
  "filter_saturation":2.0,"tone":100,"soft_light_type":-1,
  "color_temperature":4572.0,"lux_index":394.79773,
  "filter_lut_type":1,"captureMode":"common",
  "qing_tou.bin":0.97,
  "key_is_hdr_resource":true,
  "should_cached_for_user":false,
  "avgLuma":0.0,"brightLuma":0.0,"darkLuma":0.0,
  "meicam_licence_file_path":"assets:/license/…meicam.lic",
  "global_key_cache_keyword":"FilterEffect_…",
  "global_key_execute_command":"qing_tou.bin"
},"version":0.1}]
```

（上示省略路径/缓存键内部值；`*_file_path`、cache key 不是格式字段。）关键实测：

- 当前强度以 **风格文件名键 `"qing_tou.bin": 0.97`** 保存（97/100），tone仍100，filter_saturation2.0，paletteAlgoUsed true，portraitMaskUsed false，filter_lut_type1。
- `edit.project.save_option.qualityValue=97`；输出重新编码为JPEG，包含此质量选项的可能影响，不能把下面像素差全归强度算法。
- `edit.project.entity` 指向 `/edit/parametric/files/origin_1797516939323.heic` 与 `content_edit_1797516939378.jpg`，`hasContentEdit=false`；属于图库编辑工程缓存路径，未在外部公开。
- 结论：**wtmk 的 `filter.info` 是源捕获基线；Gallery 再编辑的当前值在 `edit.project.config.arguments`。** 因而后续如要解释/再编辑 Gallery 输出，应同时解析两层，不能只读 `filter.info` 就把强度报成52，也不能把新JPEG当原HEIC无损封装。

### 3.4 像素预对比（探索性，非算法结论）

`oppo_palette.py pixel-compare` macOS sips显示预览（SDR参考，非HDR增益重建）：

- 原B4（强度52）meanY=132.124，meanRGB=[144.022,129.034,127.699]。
- Gallery输出（记录强度0.97）meanY=135.810，meanRGB=[146.457,132.794,134.338]。
- B-A：meanΔY=+3.686，mean|ΔY|=3.687，RMSΔY=4.188，mean|ΔRGB通道|=4.316/255，>2通道差像素比例92.9%。`gallery/pixel-originalB4-vs-edited.json`。
- 作为方向参照：相机原片B3（强度100）meanY=137.057；B4（52）132.124。Gallery保存版位于两者之间，方向上符合强度52→97变亮，但跨HEIC→JPEG转码/质量97/场景微差都可能贡献，**不可作强度曲线定量**。
- 缺未改参数的Gallery另存对照，不计纯转码差；目前只用来确认“图库输出并非与输入逐像素相同”。

## 4. 尚未验证与当前设备状态

- 用户22:37解锁，重开和二次编辑已完成，见§6。22:41结束时手机仍在图库编辑器“风格”页（已点取消退出调色盘面板，无未保存弹窗），后续可继续操作或用返回退出。
- 未做“完成”后不改参数保存、删除/复原流程、人像mask、非零柔光、其他风格在Gallery是否可编辑等。`edit.project.entity`指向的临时工程路径在重启/清理后如何恢复未测；“复原”是否回到原B4 HEIC色彩/像素也未测。
- 新输出是 Gallery标准UltraHDR JPEG，不是相机拍照的quick中间态（虽设备权限mode770）；已稳定>数分钟、JPEG/Exif/MPF完整、私有wtmk尾合法，工具 strict校验通过。

## 5. 工具更新

`tools/research/oppo_palette.py` 已支持实测footer tags `jxrs/jxrsq/wtmk`；`inspect` 对 `wtmk` 额外输出 `gallery_edit`：
`effectName/arguments/edit.project.save_option/edit.project.entity`，并在文本摘要显示编辑参数。自包含单测新增 wtmk 回归测试，合计 **22 passed**；对 Gallery 真实输出 `validate --strict`通过。XDRemux Rust 产品解析尚未因单次发现而改动，保留为下阶段兼容任务。

## 6. 解锁后的重开与二次保存（22:38–22:41，已完成）

### 6.1 重开第一份 Gallery 输出：显示97，不显示 filter.info 的52

- 用户22:37解锁；22:38设备前台仍是 Gallery ViewGallery 看 `IMG_20261217_221539.jpg`，带 **ProXDR** 徽标（`gallery/12-after-unlock.png`）。
- 点铅笔 raw719,2963 → PhotoEditorActivity；右上显示 `复原`（红色）而非禁用`保存`，说明 Gallery 认到已有编辑工程（`gallery/13-reopen-editor.png`、`ui-reopen-editor.xml`）。
- 点底栏“风格” raw842,3013 → 清透仍被选中（uiautomator selected=true，`ui-reopen-style.xml`、`14-reopen-style.png`）。
- 点清透卡 raw720,2400 → 面板显示 **影调100、饱和度100、风格强度97、柔光无**（`15-reopen-palette-panel.png`、`ui-reopen-panel.xml`）。
- **结论**：`wtmk` 输出的显示/编辑状态优先采用 `edit.project.config.arguments["qing_tou.bin"]=0.97`；`filter.info.filterIntensity=52` 是保留的源捕获基线，不是当前编辑强度。两层都真实有效，不能互相替代。

### 6.2 在 Gallery 输出上二次改强度97→55并另存

- 当前面板内把强度滑块 raw `(868,2820)` 拖到 `(730,2820)` → UI实际 **55**（`16-second-edit-after-drag.png`、`ui-second-edit-drag.xml`）；其余仍100/100/无柔光、清透。点完成→保存→存为新图。
- 新设备文件 `IMG_20261217_224033.jpg`，2,360,452 B，SHA-256 `2fd886fa4352ee2c90ac654d50dfc5502e356b0a800d40713593298ae129627a`；拉取副本 `gallery/GalleryEdit2_B4-fromJPEG-int97-to55_IMG_20261217_224033.jpg`，设备/本地一致。第一份Gallery输出 `6cf756…`、B4原片及副本仍为原哈希不变（`device-hashes-after-second.txt`）。
- 二次输出仍为JPEG Ultra HDR + `wtmk`（footer555、JSON546、8条、连续）；`filter.info`依然与原始B4逐字节相同（**52**），`hdr.transform.data`/`watermark.device`/`image.quality.enhanced`/`private.emptyspace` blob哈希与第一份Gallery输出相同，`save_option`仍quality97；变化在：
  - `edit.project.config.arguments["qing_tou.bin"] = 0.55`
  - `edit.project.entity`内部路径/值随新工程更新
- **再次验证**：重开第二份输出进入清透再编辑，UI显示 **强度55**（`ui-reopen-second-panel.xml`、`18-reopen-second-panel.png`，MediaStore id=1000061835）。Gallery 基本参数（tone/sat/softlight）在 `filter.info` 与 `edit.project.config` 中一致；强度取最新 edit.project 的0.55，连续多层再编辑更新工程值而不改写基线 filter.info。
- 结束时点“取消”退出调色盘面板到编辑主界面的“风格”页（`19-final-phone-state.png`、`ui-final-state.xml`），未再保存。

### 6.3 二次保存后的像素预对照

- 第二份Gallery输出（记录当前强度0.55）meanY=132.303，meanRGB=[144.642,129.037,128.317]。
- 对照原B4（filter.info强度52，HEIC）meanY132.124：差 **+0.179**，均值RGB绝对通道差1.167/255，mean|ΔY|0.887，RMSΔY1.654，>2通道差像素19.1%。`pixel-originalB4-vs-edited2.json`。
- 第一份Gallery输出（0.97）vs第二份（0.55）：均值ΔY **−3.507**、mean|ΔRGB通道|3.900、85%像素有>2通道变化（`pixel-edited1-vs-edited2.json`）。结合强度0.97版meanY135.810、0.55版132.303、B4 132.124、B3(相机100)137.057：Gallery保存的像素响应与记录强度一致——高强度更亮，0.55回到接近基线的亮度。
- 注意：跨HEIC→JPEG、不同编码次数仍贡献少量差异；这里证明 **Gallery 的二次编辑确实改变成片并更新自己的新编码**，不用于量化原厂LUT曲线或作为P4模型结论。

## 7. T1 产品只读兼容落地（2026-12-17 23:00–23:07）

按后续 T1 任务，XDRemux 已实现只读 `wtmk` 支持，不合成/改写 Gallery 工程，也没有改动交付原片：

- **Rust core `container.rs`**：新增 `PrivateTailKind::{CameraJxrs,CameraJxrsq,GalleryWtmk}`、`GalleryWtmkFooter`、`gallery_wtmk_footer()`、`private_tail_kind()`、`extract_gallery_wtmk_entry()`。校验 JPEG SOI、文件最后9字节 `NUL wtmk u32LE`、`footer_value == manifest_bytes + 9`、精确 JSON 边界、至少一条有效命名条目及反向 offset/length 不越界；不接受文件中间出现 tag 或仅靠泛扫描误认。`find_extension_region`/`parse_manifest` 对验证通过的 wtmk 走精确 JSON 分支；`extract_tail_entry` 能读8条。现有 `strip_oppo_tail` 对 wtmk JPEG原样返回（不破坏工程尾）；不是相机 HEIC `jxrs`。
- **Rust `oppo_details.rs`**：`inspect` 原有 `filter` 保持源捕获基线；新增 `galleryEdit`：
  - `effectName/effectVersion/footerTag/strength/paletteAlgoUsed/portraitMaskUsed/lutType/hasContentEdit/saveOption`
  - `current`：叠加有效参数后的当前滤镜（与 `filter` 同形）；强度= style数值键×100（两位舍入），tone/saturation、色温、照度、模式、palette、softlight。只输出检查过的字段，不含许可证路径/缓存键/临时工程路径。
  - config 缺失或错误 JSON/缺参数时输出 `error`、省略 `current`，不把基线猜成当前；普通 jxrs 不产生 `galleryEdit`。
- **UI 三端**：Flutter `oppo_tail_details.dart`、Apple `VendorPrivateInfo.swift`、Harmony `VendorPrivateInfo.ts` 优先显示 `galleryEdit.current` 为「滤镜」，另有「拍摄基线」行显示 `filter`（B4型为当前97/55、基线52）；畸形工程显示「当前滤镜未知」/等价英文而不显示基线为当前。
- **真机回报实测**：Rust probe 对 `GalleryEdit_...221539.jpg` 输出 `filter.intensity=52`、`galleryEdit.strength=0.97`、`current.intensity=97.0`；对二次输出 `...224033.jpg` 输出基线52、`strength=0.55`、`current.intensity=55.0`。原B4 HEIC仍只有 `filter.intensity=52`，无 `galleryEdit`。
- **验证**：`cargo test --lib` **479 passed / 4 ignored**；`rustfmt --check` 两个改动模块通过；Flutter `oppo_tail_details_test.dart` **10 passed**（含320/390宽详情渲染既有项）；Apple `PhotoDetailsTextTests` **7 passed**；Harmony `vendor_private_info_test.mjs`通过。
- **边界**：本轮仍只读；无生成 `wtmk`/写回 Gallery 工程、无 `edit.project.entity` 缓存恢复、无 mask wtmk 样本。转换为其他载体时的规则见 §8。

## 8. 转换路径：Gallery `wtmk` JPEG 作为输入（2026-12-18）

用两份真实 Gallery 输出（`221539.jpg` 强度0.97、`224033.jpg` 强度0.55）和源 B4 HEIC 跑 `pipeline::run_pipeline`，逐项检查输出私有尾。一次性探针 `examples/wtmk_probe.rs` 未入库。

| 输入 | 输出配置 | 结果 | 输出私有尾 |
|---|---|---|---|
| Gallery `wtmk` JPEG ×2 | OPPO 默认 / `preserve` / `preserveWithoutPortrait`（HEIC） | 成功，`mode=uhdr`，分类 x7「普通拍照」 | **无**：`wtmk` 工程、`filter.info`、`hdr.transform.data`、`watermark.device` 全部不带入 |
| 同上 | Apple（HEIC） | 成功，`mode=uhdr` | 无 |
| 同上 | JPEG 输出（Apple / OPPO） | **失败**：`static HDR JPEG export container parse: meta box not found` | — |
| 源 B4 相机 HEIC | OPPO 默认 / `preserve` | 成功 | 6条 `jxrs` 原样（行为不变） |
| 源 B4 相机 HEIC | Apple / JPEG | 成功 | 无 |

**输出规则（已定，代码已固定）**：JPEG 来源的私有尾——相机 `jxrs`（Live Photo JPEG）和 Gallery `wtmk`——**一律不移植到转换后的 HEIC**，任何 `oppoCameraTail` 策略都一样。理由：

- Gallery 输出的像素已经烘焙了当前编辑；`filter.info` 是拍摄基线（强度52），单独带过去会让 OPPO 图库从错误的起点再调一遍。
- `edit.project.*` 指向图库私有缓存里的原始 HEIC，`wtmk` 又是 JPEG 专用的尾格式，搬进 HEIC 既不能被 Gallery 识别为工程，也可能被误读。
- Apple/干净输出本来就不带私有尾，不存在重复套用滤镜的风险。

此前这个结果只是**偶然成立**：尾部复制靠全文件搜索 `QTI ` 标记定位，JPEG 恰好没有。压缩数据或 EXIF/XMP 中偶然出现这4字节时，标记之后的全部字节（含 Gallery 工程）会被当成尾接到 HEIC 后面；`strip_oppo_tail` 也会在该处截断 JPEG。现在 `container::find_qti_box_start` 对 JPEG 数据直接返回无，新增单测 `jpeg_sources_never_yield_a_qti_tail_even_with_stray_marker_bytes` 先复现失败、修复后通过；真实文件的输出与修复前逐项相同。

**另发现、未在本轮修复**：任何 Ultra HDR JPEG 输入（含相机 Live Photo JPEG、去掉尾的 Gallery JPEG）选 JPEG 输出都失败，而 `plan_output` 对同一组合报告 `convertible: true`——计划与实际执行不一致，与 `wtmk` 无关，需单独处理。

**仍待真机**：输出的 HEIC 在 OPPO 图库里显示为普通照片、不可调色盘再编辑，属预期；未在真机上打开确认。

## 9. 第二轮手机实验（2026-12-17 23:56 – 12-18 00:07）

设备同上（PKJ110 / 17.0.2.300 / 图库 17.31.12），用 `tools/research/oppo_gallery_adb.py` 经无线 ADB 操作，只动研究副本，每次"存为新图"。证据：`research-artifacts/palette-p0-20261217/gallery-r2/`（截图 00–16、`pulled/` 拉回的 3 个新文件及哈希、`xdremux-out/` 推送的 2 个 XDRemux 输出、`device-hashes-after.txt`）。实验后 B4 研究副本、两份旧 Gallery 输出、移动副本的 SHA-256 与原值一致。

| # | 实验 | 结果 |
|---|---|---|
| 1 | Gallery 输出 `221539.jpg` 复制到 `/sdcard/Pictures/PaletteMove/` 后打开 | 仍显示 ProXDR；编辑器右上为"复原"，清透选中；调色盘面板显示 **100/100/97/无**（当前值，不是基线 52）。**同机换目录不影响再编辑。** 跨设备、清图库缓存未测 |
| 2a | XDRemux OPPO 输出（B4 相机 HEIC → HEIC，`jxrs` 6 条保留）推回图库 | 显示 ProXDR；调色盘面板 **100/100/52/无**，与原片一致：**图库识别为调色盘照片且可再编辑** |
| 2b | XDRemux 输出（Gallery 97 JPEG → HEIC，私有尾不移植）推回图库 | 显示 ProXDR（有增益图）；调色盘面板为中性 **00/00/无**、无强度条：**作为普通照片处理，不带调色盘状态**，符合 §8 规则 |
| 3a | B4 副本改风格 清透→琥珀 后另存（`IMG_20261218_000123.jpg`） | 切风格时影调/饱和度复位为 0/0、强度 100（不继承拍摄值）。工程：`global_key_execute_command="hu_po.bin"`、`"hu_po.bin":1.0`、`tone=0`、`filter_saturation=1.0`；`filter.info` 仍为清透/52/tone100/sat2.0 |
| 3b | B4 副本改为 标准，影调拖到 100 后另存（`IMG_20261218_000242.jpg`） | 标准无强度条。工程：`global_key_execute_command="default"`、`"default":1.0`、`tone=100`、`filter_saturation=1.0`。**图库不写空命令**；相机同风格（B1）却写 `filterType=""`、`filterEnable=0` |
| 4 | B4 副本 清透：柔光弱、饱和度 −50、强度 0 后另存（`IMG_20261218_000521.jpg`），重开 | 工程：`soft_light_type=1`（无 = −1）、`filter_saturation=0.5`、`"qing_tou.bin":0.0`；重开面板 **100/−50/0/弱** |

**由此确认的格式事实**

- `filter_saturation = 1 + UI/100` 在 −50（0.5）、−1、0、+100 四点成立，负向已实测。
- Gallery `soft_light_type`：−1 = 无，1 = 弱；中、强见 §10（中 = 0，强 = 2）。
- 风格强度存为风格键的 0–1 值；强度 0 写 `0.0`，不省略。
- 切换风格会把影调/饱和度复位为 0、强度 100；`galleryEdit.current` 只取工程值、不借拍摄基线的做法与之一致（若借基线，3a 会被显示成 tone100/sat2.0）。

**发现的显示问题（已修正，见下）**

1. 图库"标准"编辑（3b）在详情里显示为 `default，强度 100，调色盘`：内部名 `default` 外露，且标准并无强度。
2. 相机"标准"成片（B1，tone100、调色盘生效）在详情里显示为 `未启用`：`filterEnable=0` 只表示没有具名风格，不表示调色盘关闭。

修正：Rust 把图库命令 `default` 报成 `enabled: false`（与相机标准的 `filterEnable 0` 同形，不报 lut 和强度）；三端在 `enabled: false` 且调色盘生效时显示 `标准[，柔光]，调色盘`，只有调色盘也未生效才显示 `未启用`。真实文件核对：3b 与 B1 均为 `标准，调色盘`。

**工具操作要点**（已写进脚本或此处）：选中风格卡要点卡片图（描述"双击调整色彩风格"），点文字无效；面板顶部数值条可点，点"风格强度"切回十字+强度条视图；柔光是横向刻度尺，单指向左拖一格（约 208 px）即 无→弱；十字中心约 (720,2547)，约 1.58 px/单位，上 = 影调、右 = 饱和度；MediaStore 路径为 `/storage/emulated/0/…`。

## 10. 柔光档位补测（2026-12-18 00:33–00:36）

同一台设备，B4 研究副本，清透，只改柔光，"存为新图"后拉回并重开核对面板。证据：`gallery-r2/17–19-*.png`，`pulled/IMG_20261218_003324.jpg`（中）、`IMG_20261218_003500.jpg`（强）。

| 面板 | `soft_light_type` | 来源 |
|---|---|---|
| 无 | −1 | §9 实验 1–3 |
| 弱 | 1 | §9 实验 4 |
| 中 | 0 | 本节，重开显示"中" |
| 强 | 2 | 本节，重开显示"强"；刻度尺最右一档 |

取值不按强弱排序（中 = 0 夹在弱 = 1 之前），只能逐值对应，不能按大小推断。核心在 `galleryEdit.current` 里另报 `softLightLevel`（weak / medium / strong），三端显示为 `柔光（弱/中/强）`；未见过的值仍只显示 `柔光`。相机 `filter.info` 的 `softLightType` 是否同一套取值未验证（现有相机样本都是 0 且 `softLightEnable=0`），相机行不显示档位。
