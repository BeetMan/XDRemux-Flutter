# 研究 03：HarmonyOS 原生 `MovingPhoto` 写入规范与图库实测

> 立项文档：[proposals/03-harmony-moving-photo.md](proposals/03-harmony-moving-photo.md)
> 状态：**真机实测版（2026-12-13）**——Step 1（SDK + 文档调研）完成；Step 2 已导出图库内现有的动态照片并完成结构分析；Step 3 六组写入已在 HUAWEI Pura X View（OpenHarmony 7.0.0.115，API 26）上执行完毕。**5 个写入资产已全部回读：第 2、2x 组被媒体库标记为 HDR，第 4、5 组为 SDR，第 3 组的静帧在系统图库里显示为损坏。第 2、2x、4、5 组在系统图库里目视正常，第 2 组已在应用内用 `MovingPhotoView` 播放通过。用户在系统图库里对比确认：第 2 组按 HDR 正常提亮，同画面的普通版（第 5 组）不提亮。Go / No-Go 见第 6 节。**
> 分支 / Worktree：`research/harmony-moving-photo`（实验代码与本文均在分支内提交，基线 `dev/0.5.0 @ cf76e3b4`）/ `/Volumes/MacData/XDRemux/wt-harmony-moving`
> 环境：HarmonyOS SDK `26.0.0`（API 26，`26.0.0.105` Release）、DevEco Studio `26.0.0`、`devecocli 1.3.14-alpha`、`hdc Ver 3.2.0f`
> 证据标注：**[文档]** 官方文档 / SDK 声明明确写出；**[已实测]** 本机实际执行得到；**[推断]** 由已有证据推理；**[未验证]** 需真机或尚无证据；**[用户目视]** 用户在手机系统图库中查看后反馈的结果。

---

## 1. 结论速览

1. **安全控件路径能写入真正的动态照片，且不需要任何权限** [已实测，Pura X View / API 26]。流程是 `SaveButton` 点击授权 → `MediaAssetChangeRequest.createAssetRequest(context, PhotoType.IMAGE, 扩展名, { subtype: PhotoSubtype.MOVING_PHOTO })` → `addResource(IMAGE_RESOURCE, 图片)` + `addResource(VIDEO_RESOURCE, 视频)` → `PhotoAccessHelper.applyChanges()`。6 组输入中 5 组写入成功，媒体库回读 `subtype=3`（动态照片），资产出现在系统选择器的动态照片筛选结果里 [已实测]；其中 4 组在系统图库里目视正常 [用户目视]；第 2 组在应用内用 `MovingPhotoView` 播放，开始到结束 1.67 s，与视频时长一致 [已实测]。
2. **视频资源按扩展名校验，QuickTime `.mov` 原样会被拒绝** [已实测]。Apple 实况原样的 `g1.mov` 返回 `401 Failed to check video resource of moving photo`；把同一份字节改名成 `.mp4` 就能写入。`getSupportedPhotoFormats(VIDEO)` 的返回值里虽然有 `mov`，但动态照片的视频资源不接受它。可行做法是先把 MOV 无损重封装成 MP4，第 2 组已验证 [已实测]。
3. **写入内容原样落盘** [已实测]。抽检第 2、3、4 组，图片和视频的 SHA-256 都与输入逐字节一致。文件名由媒体库改写成 `IMG_<时间戳>_<序号>.<扩展名>`，图片与视频同名，显示名保留写入时的标题（`XDRLAB_*`），并归入以应用名命名的相册 `xdremux`。
4. **HDR 能否被系统识别，取决于静帧的格式** [已实测]。媒体库的 `dynamic_range_type`（0 = SDR，1 = HDR）在本机上的结果：iPhone 的 HDR HEIC（带 Apple 增益映射）→ **HDR**；本机相机拍摄的动态照片，静帧是带 ISO 21496-1 增益映射的 JPEG → HDR；Android Ultra HDR JPEG（`hdrgm`）→ SDR；SDR JPEG → SDR；把 ISO 21496-1 `tmap` 增益映射放在 HEIC 里的那种（第 3 组）→ SDR，而且系统图库解不出这张图，显示为损坏 [用户目视]。对产品来说，保留 iPhone 原始 HEIC 作为静帧，系统就会把写入的动态照片标为 HDR，并在系统图库里按 HDR 提亮显示 [用户目视]。
5. **弹窗授权路径不能创建动态照片** [文档]。`showAssetsCreationDialog`、`createAssetWithShortTermPermission`、`createAsset` 的声明均注明：传入 `subtype` 时配置不生效，只能保存 `DEFAULT` 图片。现有 `TransferPanel.saveToPhotos` 走的正是 `showAssetsCreationDialog`，因此当前「实况按图片 + 视频分别保存」的做法无法靠改参数升级为动态照片。
6. **硬约束** [文档]：动态照片的视频时长不能超过 10 s；`SaveButton` 首次使用弹确认框（本次实测已出现，点「允许」后通过 [已实测]），之后免弹窗，点击后的临时授权在 API 20+ 持续 1 分钟（API 19 及以前 10 秒）。
7. 调试 Profile 不含受限权限，因此本轮只验证了安全控件路径；`WRITE_IMAGEVIDEO` / `SHORT_TERM_WRITE_IMAGEVIDEO` 路径若要实测，需先在 AGC 申请并在 Profile 中带上该权限 [已实测-Profile 解析]。

## 2. API 26 写入路径与权限矩阵

SDK 声明来源：`…/sdk/default/openharmony/ets/api/@ohos.file.photoAccessHelper.d.ts`（本机 DevEco Studio 26.0.0 随附，5583 行）。

| 路径 | 关键接口 | 所需权限 | `MOVING_PHOTO` 子类型 | 说明 |
|---|---|---|---|---|
| A. 安全控件（推荐验证） | `SaveButton.onClick` → `MediaAssetChangeRequest.createAssetRequest` + `addResource` ×2 → `applyChanges` | 无需在 `module.json5` 声明相册权限；靠点击获得的临时授权 | **支持** [文档] | 官方动态照片指南采用此路径；视频 ≤ 10 s |
| B. 授权弹窗 | `showAssetsCreationDialog` / `showAssetsCreationDialogEx` / `createAssetWithShortTermPermission(Ex)` | 无需权限（弹窗授权）；后者需 `SHORT_TERM_WRITE_IMAGEVIDEO` | **不支持** [文档] | 声明注明「传入 subtype 配置不生效，只能保存 DEFAULT 图片」；`CreationSetting` 根本没有 `subtype` 字段 |
| C. 受限权限直写 | 同 A 的 `createAssetRequest` + `addResource` + `applyChanges`，但不经安全控件 | `ohos.permission.WRITE_IMAGEVIDEO` | 支持（接口层面） | 受限开放权限，`system_basic` + `user_grant`，需在 AGC 申请并写入 Profile；文档写「申请后立即通过」，但上架时仍按使用场景审核 |

补充事实 [文档]：

- `MediaAssetChangeRequest.addResource` 的声明明确写着「对于动态照片，可以调用两次分别添加图片和视频资源」。
- `applyChanges`、`getWriteCacheHandler` 等接口标注 `@permission ohos.permission.WRITE_IMAGEVIDEO`；配合 `SaveButton` 时由临时授权满足。
- `ohos.permission.SHORT_TERM_WRITE_IMAGEVIDEO` 的可申请场景是「无法使用安全保存控件（如 H5）」或「连续多次保存、无法逐次弹框」，AGC 审核约 3 个工作日；但对应的接口不支持 `MOVING_PHOTO`，对本需求无帮助。
- 本机调试 Profile（`io.github.beetman.xdremux.arkui`，debug，登记 6 个设备 UDID，有效期至 2027-10-31）不含任何受限权限 [已实测]。实验包 `io.github.beetman.xdremux.lab` 使用另一份调试 Profile，其中同样没有发现权限或 ACL 字段，所以本轮只验证了安全控件路径 [已实测]。

## 3. Step 1：立项问题的文档层回答

| 立项问题 | 回答 | 证据 |
|---|---|---|
| `IMAGE_RESOURCE` 是否支持带 ISO 21496-1 `tmap` 的 HEIC 与双层 HDR JPEG？ | 文档未列出格式白名单，示例用 `.jpg`；实际支持范围需在设备上调用 `getSupportedPhotoFormats(PhotoType.IMAGE)` 查询。实测：两种都能写入并原样落盘，但结果不同——Ultra HDR JPEG 可以显示、不标记 HDR；`tmap` HEIC 在系统图库里显示为损坏。iPhone 的 HDR HEIC 可以显示，并被标记为 HDR。详见 4.4 与第 5 节 | [已实测] |
| `VIDEO_RESOURCE` 是否接受 QuickTime `.mov`，还是强制 `.mp4`？ | 文档示例为 `.mp4`，未写容器限制；只规定视频时长 ≤ 10 s。实测：`.mov` 被拒（401），同样的字节改名成 `.mp4` 即可通过，说明按扩展名校验。接口没有单独的封面时间参数（`CreateOptions` 只有 `title` 与 `subtype`） | [文档] [已实测] |
| `SaveButton` 安全控件是否支持 `MOVING_PHOTO` 双资源创建？ | **支持**，但必须走 `createAssetRequest`，而不是 `showAssetsCreationDialog` | [文档] |

## 4. Step 3：隔离写入实验

### 4.1 实验入口

- 新增独立页面 `apps/harmony/entry/src/main/ets/lab/MovingPhotoLab.ets`，仅在启动参数 `lab=movingPhoto` 时加载，正式页面与设置流程未改动。
- 实验包使用独立包名 `io.github.beetman.xdremux.lab`，应用名资源改为 `XDRemux Lab`（包内资源已确认；系统安全确认框里显示的仍是「XDRemux」）。它与正式包 `io.github.beetman.xdremux.arkui` 互不覆盖、沙盒独立，避免与设备上正在测试的正式应用互相干扰 [已实测]。
- 启动命令：`hdc shell aa start -b io.github.beetman.xdremux.lab -a EntryAbility --ps lab movingPhoto`
- 页面能力：查询媒体库支持的图片 / 视频扩展名；列出沙箱 `files/lab/` 下的输入文件；导出本机动态照片的图片与视频资源；按组写入；选择动态照片回读属性并用 `MovingPhotoView` 播放。
- 证据落盘：每次操作追加到 `files/lab/lab-log.txt`；每次写入在 `files/lab/lab-result.jsonl` 追加一行 JSON（成功与否、错误码、资产 URI、`subtype` / `dynamic_range_type` / `duration` / 宽高 / 拍摄时间、耗时）。

### 4.2 输入样本

样本目录：`/Volumes/MacData/XDRemux/test-media/harmony-moving-lab/`（不入 Git）。

| 组 | 图片 | 视频 | 目的 |
|---|---|---|---|
| g1 | `g1.heic`：iPhone 实况 `IMG_3715.HEIC` 原文件，5712×4284，带 Apple 增益映射元数据 | `g1.mov`：iPhone 实况原文件，QuickTime 容器，含 3 条 HEVC 轨（1920×1440 主画面、256×192 灰度、128×96 10-bit BT.2020；后两条推测为增益映射视频与辅助轨 [推断]），30 fps，1.72 s | 立项组 1：原样写入 |
| g2 | `g2.heic`：同上 | `g2.mp4`：仅取主画面轨无损重封装（`-c copy`），HEVC `hvc1`，1.77 s；没有带入音轨（原 MOV 里有一条 PCM 音轨） | 立项组 2：无损重封装 MP4 |
| g2x | `g2x.heic`：同上 | `g2x.mp4`：`g1.mov` 的原始字节，仅改扩展名 | 诊断：媒体库按内容还是按扩展名判断容器 |
| g3 | `g3.heic`：OPPO 转 ISO HDR HEIC，4416×6624 | `g3.mp4`：HEVC 10-bit HLG + AAC，1944×1296，2.18 s | 立项组 3 |
| g4 | `g4.jpg`：OPPO Find X8 Ultra 的 `大师 1x.jpg`，3072×4608，Android Ultra HDR JPEG：MPF 第二幅为增益映射图，带 `hdrgm` XMP，Display P3 ICC | `g4.mp4`：HEVC 10-bit HLG + AAC，2.80 s | 立项组 4 |
| g5 | `g5.jpg`：由 `IMG_3715.HEIC` 转出的 SDR JPEG，5712×4284 | `g5.mp4`：同 `g2.mp4` | 对照：排查「HEIC 封面不被接受」与「动态照片路径本身失败」 |

### 4.3 构建验证

- `devecocli check arkts`：0 错误（修正了两处 SDK 命名：`deviceInfo.sdkApiVersion`、`PhotoKeys.DISPLAY_NAME`）[已实测]
- `devecocli build --product default --build-mode debug`：BUILD SUCCESSFUL [已实测]，产出未签名包，解包确认 `bundleName` 为 `io.github.beetman.xdremux.lab`、实验页已打入。为 `.lab` 包名生成调试签名后，`devecocli build --product lab --build-mode debug` 产出签名包，并已安装到真机 [已实测]。
- 静态检查对 `applyChanges`（需 `WRITE_IMAGEVIDEO`）与 `getAssets` / `requestMovingPhoto` / `requestContent`（需 `READ_IMAGEVIDEO`）给出权限告警。真机结果表明这些告警不构成阻塞：安全控件点击后的临时授权足以完成 `applyChanges`，经系统选择器选中资产后的临时读授权足以完成 `getAssets` 与 `requestMovingPhoto` [已实测]。

### 4.4 真机实测记录

设备：HUAWEI Pura X View（VOL-AL00，OpenHarmony 7.0.0.115，API 26）；应用：`io.github.beetman.xdremux.lab`，debug 构建，调试 Profile 不含受限权限。以下均为 [已实测]，原始记录在 `/Volumes/MacData/XDRemux/test-media/harmony-moving-lab/results/`。

| 组 | 输入 | 写入 | 耗时 | 媒体库回读属性 | 落盘文件 | 系统图库目视 |
|---|---|---|---|---|---|---|
| g1 | `g1.heic` + `g1.mov` | **失败**，`401 Failed to check video resource of moving photo` | 9 ms | — | — | — |
| g2 | `g2.heic` + `g2.mp4` | 成功 | 141 ms | `subtype=3`，`dynamic_range_type=1`，`duration=1767`，5712×4284 | `IMG_1797099172_1028.heic` + `.mp4`，与输入逐字节一致 | 正常，HDR 提亮 [用户目视] |
| g2x | `g2x.heic` + `g2x.mp4`（MOV 字节） | 成功 | 68 ms | `subtype=3`，`dynamic_range_type=1`，`duration=1721`，5712×4284 | `IMG_1797099180_1029.heic` + `.mp4` | 正常 [用户目视] |
| g3 | `g3.heic` + `g3.mp4` | 成功 | 76 ms | `subtype=3`，`dynamic_range_type=0`，`duration=2181`，宽高读出为 `0 × 0` | `IMG_1797099189_1030.heic` + `.mp4`，与输入逐字节一致 | 有动态照片角标，静帧显示为损坏 [用户目视] |
| g4 | `g4.jpg` + `g4.mp4` | 成功 | 86 ms | `subtype=3`，`dynamic_range_type=0`，`duration=2799`，3072×4608 | `IMG_1797099197_1031.jpg` + `.mp4`，与输入逐字节一致 | 正常 [用户目视] |
| g5 | `g5.jpg` + `g5.mp4` | 成功 | 67 ms | `subtype=3`，`dynamic_range_type=0`，`duration=1767`，5712×4284 | `IMG_1797099206_1032.jpg` + `.mp4` | 正常，不提亮 [用户目视] |

回读方式：在实验页经系统选择器逐个选中资产后读取属性 [已实测]。系统图库目视一列来自用户在手机图库中的查看反馈 [用户目视]。第 2 组另在实验页用 `MovingPhotoView` 加载并播放：从 `onStart` 到 `onFinish` 相隔 1.67 s，播放期间画面在变化 [已实测]。声音没有确认 [未验证]。HDR 显示效果：用户在系统图库里全屏对比第 2 组和第 5 组（同一画面），第 2 组按 HDR 正常提亮，第 5 组不提亮 [用户目视]。

补充说明：

- **写入后立即回读读不全**：`applyChanges` 返回的资产对象上只有 `subtype` 可读，其余属性报 `14000014`；紧接着调用 `getAssets` 返回 `14000011 System inner fail`。原因是缺少读授权，还是资产尚未完成扫描，没有定位 [推断]。改走系统选择器选中资产后再回读，属性可以读出 [已实测]。
- **第 1 组与诊断组只差视频资源的扩展名**：两者视频字节相同，`.mov` 被拒而 `.mp4` 通过，所以 401 来自扩展名校验，与视频内容无关 [已实测]。诊断组落盘的 `.mp4` 内部仍是 QuickTime 容器，系统图库目视正常 [用户目视]；这只是这一台设备上的结果，产品实现仍应采用第 2 组的无损重封装。
- **第 3 组的静帧在系统图库里显示为损坏**：落盘文件与输入逐字节一致，macOS 能把它解码成 4416×6624，媒体库读出的宽高却是 `0 × 0` [已实测]。也就是说文件写入没有出错，是系统图库解不出这种 HEIC [推断]。这张 HEIC 的结构是：兼容品牌 `heic`、`mif1`、`tmap`、`MiHE`、`MiHB`；主图由 512×512 的分块拼成（4416×6624，8-bit 4:2:0），另带一张按 ISO 21496-1 存放的增益映射图（2208×3312，10-bit PQ / BT.2020）[已实测]。究竟是增益映射、品牌还是分块导致解码失败，尚未定位 [未验证]。
- **写入成功的资产在选择器里的位置**：系统选择器「所有相册」下出现名为 `xdremux` 的相册，恰好包含这 5 个资产 [已实测]。
- **HDR 标记跟静帧走，不跟视频走**：第 2、5 组的视频相同，静帧分别是 iPhone 的 HDR HEIC 和由它转出的 SDR JPEG，前者 `dynamic_range_type=1`，后者为 0 [已实测]。屏幕上的表现与标记一致：第 2 组提亮，第 5 组不提亮 [用户目视]。各静帧格式的识别结果见第 5 节。
- **`date_taken` 取自静帧的拍摄时间**：第 2、2x、5 组都读出 1788255330，第 4 组读出 1788258173，都是各自原片的 EXIF 时间 [已实测]。第 3 组读出的是写入时刻；它的 EXIF 没有被解析（ffprobe 读取时也报 TIFF 头无效），原因推测与此有关 [推断]。
- **样本的音轨**：`g1.mov` 里有一条 PCM 音轨，重封装得到的 `g2.mp4` 没有带入，所以第 2、5 组没有声音是样本造成的，不是平台限制；原机动态照片的视频音轨是 AAC-LC [已实测]。带音轨的写法还没有验证 [未验证]。
- **`MovingPhotoView` 不会随 `movingPhoto` 参数变化而重新加载**：连续选中不同资产时，画面停留在旧资产上。把承载它的条件分支先置为 false、下一帧再置为 true 来重建组件，之后就正常了 [已实测]。

会话过程：首轮实验页可以启动，12 个输入样本导入成功，但应用因同包名被另一任务覆盖安装而终止（系统日志 `PROCESS_KILL … reason=UpgradeApp`），当时未点击任何保存控件。第二轮改用独立包名后完成上表的全部写入。回读进行到第 3 组时，手机屏幕被切到另一个应用的页面，屏幕操作随即停止，其余 4 组的回读没有做。之后用户在系统图库里自行查看了这 5 个资产，结果见上表「系统图库目视」一列。第三轮在另一任务结束、手机解锁后，补完 5 个资产的回读和应用内播放验证，并导出了一条本机相机拍摄的动态照片作为对照。最后用户在系统图库里对比了第 2 组和第 5 组，确认第 2 组按 HDR 提亮。

## 5. Step 2：原机动态照片结构对照

取样对象是图库里的三组原机动态照片 [已实测]：`IMG_20260428_174247`、`IMG_20260428_175800`（EXIF 显示拍摄设备为 HUAWEI Pura 90 Pro Max，用 `mediatool recv` 导出）和 `IMG_20261130_021333`（**本机 Pura X View 相机拍摄**，在实验页选中后导出图片与视频的原始字节）。样本保存在 `/Volumes/MacData/XDRemux/test-media/harmony-moving-lab/native/`。三组的结构一致，下表以本机样本为准。

| 项目 | 图库里的原机动态照片 | 本次写入的资产 |
|---|---|---|
| 文件组织 | 同名 `.jpg` + `.mp4`；磁盘文件名 `IMG_<时间戳>_<序号>`，显示名 `IMG_YYYYMMDD_HHMMSS` | 组织方式相同；显示名保留写入时的标题 `XDRLAB_*`，归入应用名相册 `xdremux` [已实测] |
| 静帧 | JPEG Baseline，8-bit，4:2:0；4320×6240（Pura 90 Pro Max 样本）或 5760×4320（Pura X 样本）；带 MPF，第二幅图是增益映射图（Pura X 样本为 2048×1536）。Pura X 样本另有 APP2 标记 `urn:iso:std:iso:ts:21496:-1`、`ImageDescription` 为 `_cuva`，ICC 为 `sRGB EOTF with DCI-P3 Color Gamut`，增益映射图自带的 ICC 标记为 HLG；没有 `hdrgm` XMP [已实测] | 原样保存，不转码 [已实测] |
| 视频 | MP4（`mp42`），HEVC Main 10，1920×1440，10-bit，全范围，BT.2020 + HLG；30、25 或 120 fps（Pura X 样本为 120）；2.4–3.2 s；4.9–11.6 Mbps；编码器标记 `CUVA HDR Video`；AAC-LC 48 kbps 音轨；另有一条定时元数据轨 [已实测] | 原样保存，不转码 [已实测] |

媒体库对静帧 HDR 格式的识别结果 [已实测]（`dynamic_range_type`：0 = SDR，1 = HDR）：

| 静帧格式 | 来源 | `dynamic_range_type` | 系统图库显示 |
|---|---|---|---|
| JPEG + ISO 21496-1 增益映射（`_cuva`） | 本机相机拍摄的原机动态照片 `IMG_20261130_021333` | 1 | 原机资产 |
| HEIC + Apple 增益映射（XMP `HDRGainMapHeadroom`） | iPhone 实况，第 2、2x 组 | 1 | 正常，HDR 提亮 [用户目视] |
| JPEG + Android Ultra HDR 增益映射（`hdrgm`） | OPPO Find X8 Ultra，第 4 组 | 0 | 正常 [用户目视] |
| SDR JPEG | 第 5 组 | 0 | 正常，不提亮 [用户目视] |
| HEIC + ISO 21496-1 `tmap` 增益映射 | 第 3 组 | 0 | 静帧显示为损坏 [用户目视] |

对照含义 [推断]：动态照片的配对关系由媒体库维护，静帧文件里没有记录视频的标记；视频统一是 HLG 10-bit，资产是否算 HDR 由静帧决定（见 4.4）。面向 HarmonyOS 输出时，iPhone 原始 HEIC 可以原样保留，会被识别为 HDR 并在系统图库里提亮显示；Android 的 Ultra HDR JPEG 和 ISO HDR HEIC 在这台设备上都不会被识别为 HDR，后者还会让静帧无法显示。

## 6. Go / No-Go 判定

**写入、图库显示、应用内播放和 HDR 显示判定为 Go。** 对照立项文档的三个 Go 条件：

- **③ 无需受限权限：成立** [已实测]。调试 Profile 不含受限权限，安全控件路径照样写入成功。
- **① 系统图库能识别并播放：成立（4 组）。** 4 组在系统图库里目视正常 [用户目视]；第 2 组在应用内用 `MovingPhotoView` 加载并播放成功 [已实测]；声音未确认 [未验证]。例外是 ISO 21496-1 `tmap` HEIC 静帧（第 3 组）：有动态照片角标，但静帧显示为损坏 [用户目视]，不能使用。
- **② HDR 点亮：iPhone HEIC 这条路径成立。** 保留 iPhone 原始 HEIC 作为静帧时，媒体库把资产标记为 HDR（`dynamic_range_type=1`）[已实测]，与本机相机拍摄的原机动态照片一致。用户在系统图库里全屏对比：第 2 组（HDR 版）正常提亮，第 5 组（同画面的普通版）不提亮 [用户目视]。Android Ultra HDR JPEG 和 ISO HDR HEIC 两种静帧不会被标记为 HDR。

落地约束 [已实测]：视频资源必须用 `.mp4` 扩展名，Apple 实况的 MOV 要先无损重封装成 MP4（本轮样本没有带入音轨，带音轨的写法 [未验证]）；静帧不要用 ISO HDR HEIC。视频时长不得超过 10 s [文档]。

## 7. 真机会话操作清单

安装前要为 `.lab` 包名准备调试签名，本机已经生成，材料名以 `lab_harmony_` 开头，与正式包使用的 `default_harmony_` 材料互不影响 [已实测]。为此在本机的 `apps/harmony/build-profile.json5` 里加了一个名为 `lab` 的 product，这份改动只在本地保留，没有入库。

```sh
export DEVECO_CLI_STUDIO_PATH=/Volumes/MacData/Applications/DevEco-Studio.app   # devecocli 需要它定位 DevEco Studio
devecocli auth login --no-prompt                      # 华为开发者账号登录，在浏览器里完成授权
devecocli signature generate --product lab            # 生成调试证书与 Profile
devecocli build --product lab --build-mode debug      # 产出签名包
```

真机会话的操作顺序：

```sh
HDC=/Volumes/MacData/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc
APP=io.github.beetman.xdremux.lab                      # 实验包独立包名，不覆盖正式应用
SANDBOX=/data/app/el2/100/base/$APP/haps/entry/files/lab
HAP=/Volumes/MacData/XDRemux/wt-harmony-moving/apps/harmony/entry/build/lab/outputs/default/entry-default-signed.hap
LAB=/Volumes/MacData/XDRemux/test-media/harmony-moving-lab

"$HDC" list targets                                   # 确认设备在线
"$HDC" install "$HAP"                                 # 独立包名，首次安装
python3 "$LAB/lab_server.py" 8765 &                   # 电脑侧提供样本清单与文件
"$HDC" rport tcp:8765 tcp:8765                        # 手机的 127.0.0.1:8765 反向转发到电脑
"$HDC" shell aa start -b $APP -a EntryAbility --ps lab movingPhoto
# 在实验页点「从电脑导入输入文件」，再逐组点击保存控件，然后取回证据：
# 回读属性：点「选择动态照片并回读」，在系统选择器的「所有相册 › xdremux」里选中资产。
mkdir -p "$LAB/results"
"$HDC" shell cat "$SANDBOX/lab-result.jsonl" > "$LAB/results/lab-result.jsonl"
"$HDC" shell cat "$SANDBOX/lab-log.txt" > "$LAB/results/lab-log.txt"
```

注意：

- `hdc shell` 与 `hdc file send` 无法写入应用沙盒：在 `files/` 下建目录或文件均返回 Permission denied，读取正常 [已实测]。因此输入样本改由实验页经反向端口从电脑下载。
- 实验包与正式包包名不同，安装不会覆盖设备上的正式应用，也不共用它的转换队列等数据。
- 实验资产以标题前缀 `XDRLAB_` 命名，可在图库中按名称批量删除。
- 核对落盘文件：`hdc shell mediatool query XDRLAB_g3.heic -p` 按显示名（要带扩展名）查到路径后，用 `hdc shell mediatool recv /storage/media/local/files/Photo/<目录>/<文件名> /data/local/tmp/xdrw/` 导出到临时目录再校验；查询结果里 `/storage/cloud/100/files/...` 形式的路径不能直接用于导出 [已实测]。

## 8. 环境记录

- 本机 DevEco Studio 实际位于 `/Volumes/MacData/Applications/DevEco-Studio.app`；`/Applications/DevEco-Studio.app` 只是一个版本号 1.0 的空壳。`devecocli` 需要设置 `DEVECO_CLI_STUDIO_PATH` 指向真实安装目录，否则报「DevEco Studio installation not found」[已实测]。
- `devecocli` 安装在 `/opt/homebrew/bin`，不在本会话默认 `PATH` 中；`exiftool` / `ffmpeg` / `ffprobe` 同样需要显式加入 `PATH` [已实测]。
- 构建前用 `tools/ohos/prepare_harmony_native.sh` 把主检出已编好的 Rust 核心、传输库与 DevEco 的 `libc++_shared.so` 暂存到 worktree（均不入库）[已实测]。
- 本地已部署 API 26 模拟器（Mate 90 Pro 等），但 `devecocli emulator` 要求先接受许可协议；未经授权未代为接受，故本轮未在模拟器上预跑 [已实测]。
