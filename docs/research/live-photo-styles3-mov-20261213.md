# 研究 04 报告：Apple 实况照片 `.mov` 的 Styles 3 伴随轨逆向（Step 1 + Step 3 原型）

> 立项：[proposals/04-apple-live-photo-styles3-mov.md](proposals/04-apple-live-photo-styles3-mov.md)
> 分支：`research/live-photo-styles3-mov`（worktree `../wt-live-styles3-mov`），基线 `dev/0.5.0 @ cf76e3b4`
> 日期：2026-12-13
> 剖析工具（研究专用，不入生产 crate）：`tools/research/live_photo_moov_dump.py`
> 标记：`[已实测]` = 本机对真实样本逐字节验证；`[推断]` = 结构性推测；`[未验证]` = 需真机 Photos 实验

---

## 0. TL;DR

1. `[已实测]` **Styles 3 `.mov` 与 Styles 2 `.mov` 的唯一结构差异**：多一条逐帧 `mebx` 轨 `com.apple.quicktime.texturestyle-info`，以及 movie 级 `meta` 多 4 个 `texturestyle.*` 键。**没有**新增 auxv 轨、没有逐帧分割辅助视频。提案 §4 的 No-Go 分支（强依赖逐帧神经网络辅助视频轨）不成立。
2. `[已实测]` 我方 `MovieStyleLevel::Full` 合成的 `texturestyle.*` 四键与原生逐字一致；`texturestyle-info` / `smartstyle-info` 两轨的 `stsd` 条目与原生**字节级相同**（117B / 115B，plain key 原子模板）。
3. `[已实测]` 现行缺口在另一条路径：`pair_apple_live_movie` 遇到**已带 Styles 轨的 MOV**（如 `IMG_3715.mov`）时整文件原样保留，于是缺 texturestyle 轨 + 四键。本研究已在研究分支原型化最小升级器 `upgrade_styled_movie` 只补这一轨 + 四键（源样本字节不动），真样本验证通过、配对仍有效。
4. `[已实测]` Step 2 已在本机 macOS 27.2.1「照片」完成（程序化 AAE 导入 + 渲染导出）：**带 TextureStyle 调整的实况照片若 MOV 缺 `texturestyle-info` 轨，「照片」渲染时在 `connectPhotographicStyleToPipeline` 断言崩溃（SIGABRT）**；原生轨与本原型升级轨均可正常渲染。这把升级器从「结构对齐」升级为**防崩溃必需项**，见 §5。
5. `[已实测]` 样本前置条件已满足：`test-media/sources/iphone-18-pro-live/` 有 7 组 iPhone 18 Pro 实况原件（5 组 iPhone19,2 + 2 组 iPhone19,3 Pro Max）。但 7 组都是拍摄时 `Preset=Standard` 的捕获件，MOV 内不存在「编辑后 Styles 3」样本（见 §5）。

## 1. 对提案 §1 现行行为描述的核验与更正 `[已实测]`

提案成文时行号为 `pipeline.rs#L837-L905`，现行代码（`cf76e3b4`）配对逻辑在 `pair_apple_live_movie`（`xdremux/rust/src/pipeline.rs:879` 起）。行为描述有两处不准确，特此更正（代码事实优先）：

| 提案表述 | 现行代码事实 |
|---|---|
| 「若原 `.mov` 没有伴随轨，会按 **Styles 2 规范**补写」 | 不准确。`attach_style_tracks` 在 `Full` 级只要静帧带 `texture_styles` 项，就写 `texturestyle-info` 轨 + `texturestyle.*` 四键（`live_photo_styles.rs` 的 `style_movie_items` / `texturestyle_info_payload`，Full 分支）。即合成路径已是 Styles 3 形状。 |
| 「若原 `.mov` 已带 Styles 2 伴随轨则原样字节级保留」 | 准确。`movie_has_style_tracks()`（搜 `smart-style-linear-thumbnail` tagc）为真即跳过。实测：`test-media/p0-2-verify/out/IMG_3715_iso.pvt/IMG_3715_iso.mov` 与源 `IMG_3715.mov` **SHA-256 完全相同**。这条路径正是缺口所在。 |

## 2. Step 1：moov 轨道结构对照 `[已实测]`

样本：Styles 2 = `IMG_3715.mov`（iPhone Air，2,856,195B）；Styles 3 = iPhone 18 Pro 7 组 MOV（`IMG_0004/0005/0009/0010/0011` 为 19,2，`IMG_0282/0283` 为 19,3 Pro Max）。两代轨道清单如下（`id` 为 tkhd track_ID）：

| # | 轨道 | Styles 2 (3715) | Styles 3 (0004 家族) | Styles 3 (0282 家族) |
|---|---|---|---|---|
| 1 | `vide` hvc1 1920×1440 `colr nclc 12/1/6` | id=1，45 样本 | id=1，85 样本 | id=1，56 样本 |
| 2 | `auxv` sky 256×192 HEVC 8-bit | id=2 | id=2 | id=2（无 `vmap` tref） |
| 3 | `auxv` smart-style-linear-thumbnail 128×96 Main10 `colr 9/1/9` + `logs com.apple.rec2020.apple-log` | id=3 | id=3 | id=3（无 `vmap`） |
| 4 | `auxv` person 256×192 | id=4 | id=4 | id=4（无 `vmap`） |
| 5 | `auxv` skin 256×192 | id=6 | id=6 | id=5（无 `vmap`） |
| 6 | `soun` lpcm 48kHz | id=7 | id=7 | id=6 |
| 7 | `mebx` `video-orientation`（1 样本 2B） | id=8 | id=8 | id=11 |
| 8 | `mebx` `live-photo-info`（逐帧二进制，136–232B/帧） | id=9 | id=9 | id=7 |
| 9 | `mebx` `smartstyle-info`（逐帧 bplist） | id=10 | id=10 | id=8 |
| 10 | **`mebx` `texturestyle-info`（逐帧 bplist）** | **不存在** | **id=11** | **id=9** |
| 11 | `mebx` `still-image-time`（1 样本 105B） | id=11 | id=12 | id=10 |

要点：

- **`handler` 构成完全一致**（`vide`×1、`auxv`×4、`soun`×1、`meta/mebx`×4→5）。新轨是纯定时元数据 `mebx`，不是视频轨；`colr` 描述无变化。
- 0282 家族（Pro Max）的 `auxv` 无 `vmap` 引用、mebx 多数只有 `cdsc` 无 `cdep`、track id 连续无缺号、movie meta 额外多 `live-photo.subject-relighting-applied-curve-parameter`（f32 `0x3eef8000`≈0.4767）。这组差异更像[推断]不同捕获模式/机型的编码配置，与 Styles 3 本身无关；`[未验证]` 其成因。
- `auxv` 样本数与视频帧数并不恒等（sky/person 隔帧采样更少、skin 有时与视频同数有时更少），与 Styles 代次无关，属捕获时采样策略。

### 2.1 movie 级 `meta` 差异 `[已实测]`

两代共有 17 个键（location、live-photo.auto、content.identifier、vitality-score/version=4、smartstyle 六键、make/model/software/creationdate 等）。Styles 3 独多 4 键，值与我方 `style_movie_items(Full)` 合成值**逐字相同**：

| 键 | 类型 | 原生值（7/7 组一致） |
|---|---|---|
| `com.apple.quicktime.texturestyle.rendering-version` | 21 (u32) | `1` |
| `com.apple.quicktime.texturestyle.preset` | 21 (u64) | `1`（8 字节大端） |
| `com.apple.quicktime.texturestyle.intensity` | 23 (f32) | `1.0` |
| `com.apple.quicktime.texturestyle.grain` | 23 (f32) | `0.0` |

既有六键亦无变化：`smartstyle.rendering-version`=1(u32)、`tone`/`color`=0.0f、`intensity`=1.0f、`bypassed`=1(u8)、`cast`=1(u64)。

### 2.2 `smartstyle-info` 每帧 bplist `[已实测]`

Schema（3715 与 0004 家族一致）：`{0:16, 3:<516B tone curve>, 4:<f32 exposure>, 5:<int>, h:<f32>}`，版本号 `0=16` 两代相同（无版本升级）。逐帧看（0004，85 帧）：`0` 恒定，`4` 62 个不同值（7.03–7.94 首尾），`5` 2 值（2→0），`h` 12 值，**tone curve 本身也逐帧变化**（非恒定）。0282 家族额外多一个 `m` 键（约 0.998，2 个值）`[推断]` 为机型相关字段，含义未定。

即原生 `smartstyle-info` 是**逐帧实测**载荷，而我方合成以静帧单帧载荷重复填满每帧（见 §4 保真度差距）。

### 2.3 `texturestyle-info` 每帧 bplist `[已实测]`

Schema 与我方 `texturestyle_info_payload()` 字段集完全相同（8 键）：

```json
{"Preset":"Standard","CaptureType":"None","PortType":"PortTypeBack",
 "CaptureMode":"LivePhoto","BrightnessValue":<逐帧 f64>,
 "TextureStyleFaceAttitudeMetadata":[{"faceID":14,"faceYaw":11.0,"facePitch":359.0,"faceRoll":280.0}],
 "HardwareModel":"iPhone19,2","TextureStylePeopleDataVersion":3}
```

逐组实测：

| 样本 | 帧数 | BrightnessValue | 人脸姿态 | Preset / HardwareModel |
|---|---|---|---|---|
| IMG_0004 (19,2) | 85 | 85/85 帧有，79 个不同值，8.167–8.589 | 每帧 1 脸 | Standard / iPhone19,2 |
| IMG_0005 (19,2) | 86 | 86/86，18 个不同值，7.445–7.514 | 0 脸（空数组） | Standard / iPhone19,2 |
| IMG_0282 (19,3) | 46 | **44/46**（第 8、25 帧缺键），37 个值，−0.055–0.177 | 每帧 1 脸 | Standard / iPhone19,3 |
| IMG_0283 (19,3) | 54 | 52/54，45 个值，−0.055–0.177 | 1–2 脸 | Standard / iPhone19,3 |

结论：

- `BrightnessValue` 是每帧实测值且**键可缺省**（0282 有 2 帧缺）。19,2 家族在 7.4–9.9，19,3 家族在 ≈0 —— 两簇分野 `[推断]` 可能与捕获模式（af/曝光统计口径）有关，语义未定，不可直接拿静帧参数替代。
- `TextureStyleFaceAttitudeMetadata` 是每帧人脸姿态列表（faceID/yaw/pitch/roll），无人脸时为空数组（0005 全程空）。
- `Preset` 在全部捕获样本中恒为 `Standard`；`HardwareModel` 用板名 `iPhone19,2/19,3` 而非营销名。
- 全部 7 组样本是拍摄原件，**没有任何一组是 Photos 编辑后（柔肤/胶片滑杆拉动）的 MOV**——编辑行为只能靠 Step 2 实验获得（估计 Photos 编辑时只改 movie meta 的 `texturestyle.preset/intensity/grain` 与 `.aae`，逐帧轨基本不动；此为 `[推断]`）。

## 3. 与我方合成轨的逐字对比 `[已实测]`

用现行 `lp_style_tracks`（主 checkout 预编译二进制，`cf76e3b4` 同源）以 `Full` 级别对一条无风格轨 MOV（`test-media/conversions/singles/IMG_20261014_215647.jpg_iso.mov`）+ `IMG_3715_iso.heic` 合成，dump 对比原生：

- `texturestyle-info` 的 `stsd` 条目：原生 117B 与合成 117B **逐字节相同**（plain key 原子：`keyd(mdta+名) + dtyp(0/0) + sdpd/sdpi(0)`，与原生 smartstyle/texturestyle 轨同模板）；`smartstyle-info` 同理 115B 逐字相同。
- movie meta 四键逐字相同（§2.1）。
- 载荷保真差距（合成侧固定值 vs 原生逐帧实测值）：
  - `BrightnessValue` = 0.0 恒定（原生逐帧变化，19,2 家族约 7–10，19,3 约 0）。
  - `TextureStyleFaceAttitudeMetadata` = `[]` 恒定（原生有人脸时逐帧带姿态；0005 类无人样本则原生也是 `[]`，此差距仅在有人像时存在）。
  - `smartstyle-info`：合成以静帧载荷重复每帧，且 Full 级多写一个 `b=0.0` 键（0004 家族原生无 `b`，0282 家族而是 `m`——两代原生都不带 `b` `[已实测]`）；原生 tone/exposure 逐帧变化。
  - `HardwareModel` 取自静帧 `texture_styles` 项（本次 iso 静帧恰为 `iPhone19,2`，与原生惯例一致；若上游 donor 写营销名则会偏离惯例 `[推断]`）。

## 4. Step 3 原型：`upgrade_styled_movie`（研究分支已实现）

真实差异存在且仅为元数据面，故按提案 Step 3 在研究分支做了最小升级器，并接进 `pair_apple_live_movie`：

- 新增 `pub fn movie_has_texture_tracks`（`live_photo_styles.rs:1107`）、`pub fn upgrade_styled_movie`（`:1124`）、内部 `upgrade_with`（`:1140`）；把 `attach_with` 尾部输出组装抽为共用 `rebuild_movie`（`:1376`），attach 路径行为不变（测试全绿为证）。
- 行为矩阵：
  - MOV 无风格轨 → 委托原 `attach_style_tracks`（全合成）。
  - MOV 已有风格轨、级别 `< Full` 或静帧无 `texture_styles` 或轨已存在 → 原样返回（幂等）。
  - MOV 已有风格轨且静帧带质感、`Full` → 只追加一条 `texturestyle-info` mebx 轨（tref `cdsc+cdep`，与原生 0004 家族一致）并合并四键（`merge_movie_meta` 对已有键跳过，故 smartstyle 六键不会被覆盖）；源 `mdat` 样本字节与 chunk 偏移不动，新样本入尾部新 `mdat`。
- `pipeline.rs:909` 接线：静帧带 Styles 时，无轨走 attach、已带轨且 Full 走 upgrade、`movieStylesAttached` 反映实际变化。
- 新增单测 `upgrade_adds_texturestyle_track_to_styled_movie`（`live_photo_styles_tests.rs:415`）：Info 级合成 Styles 2 MOV → upgrade → 轨数 +1、四键存在、源前缀字节与配对 CID 不变、幂等、无 texture/低级别 no-op。
- 真样本验证 `[已实测]`：`IMG_3715.mov` + `IMG_3715_iso.heic`（静帧已升 Styles 3）→ 输出 2,869,488B（+13,293B），11 tracks，texturestyle 轨 id=12、45 帧、stsd 117B 与原生模板同形，ffprobe 可解析，`existing_pair_is_valid=true`。与原生仅两处顺序差异：新轨追加在末尾（原生插在 `still-image-time` 之前），track id 因此不同——id 本身无语义要求 `[推断]`。

验证命令：

```sh
cargo test --lib live_photo_styles   # 13 passed（含新用例）
python3 tools/research/live_photo_moov_dump.py <mov>   # 结构 dump
```

> 注：fresh worktree 需先把主 checkout 的 `xdremux/rust/vendor/x265` 链进来（`vendor/*` 被 gitignore，worktree 不自动带），且全量 `cargo test --lib` 的 3 个 styles3 用例需 `XDREMUX_TEXTURE_ADAPTER` 指向现成二进制，否则报 helper not found（环境问题，与本次改动无关；补上后 472 passed / 4 ignored）。

### 尚存保真度差距（原型未解决，待定论）

1. `BrightnessValue=0.0` vs 原生逐帧值——语义未明（两簇分布），需先破译或做开关实验（Step 2）判断 Photos 是否读它。
2. `FaceAttitudeMetadata=[]` vs 原生逐帧人脸姿态——有人像时偏离；同样待 Step 2 判断是否影响质感渲染作用域。
3. `smartstyle-info` 合成为静帧重复 + 多一个 `b` 键——既有行为，非本次引入。
4. 轨顺序/id 与原生不同（追加末尾）。

## 5. Step 2：本机 macOS「照片」黑盒实验已执行 `[已实测]`

方法（无需手点滑杆）：构造 AAE 调整文件（raw-deflate JSON，模板取样张 `IMG_3265.AAE`，改 `TextureStyle={preset:"Filmic", intensity:1.0, grainIntensity:1.0}`，SemanticStyle 置 Standard 中性）→ 与 HEIC+MOV 同组经 AppleScript `import` 导入本机「照片」库（`hasadjustments=True` 已核）→ 用脚本 `export ... using originals false` 请求照片渲染编辑版。导入须注意：同 CID 的多组文件会被去重合并，须给每组换新 ContentIdentifier（等长替换 HEIC/MOV 内 ASCII CID）后分别导入。

结果：

| 资产 | MOV 轨 | 渲染导出结果 |
|---|---|---|
| 原生 IMG_0004 + AAE | 原生含 texturestyle-info | ✅ 正常导出渲染 JPEG（20MB） |
| 3715 current + AAE（现行版，Styles 2 MOV） | **缺 texturestyle-info** | ❌ **崩溃×2**（见下） |
| 3715 upgraded + AAE（原型升级后） | 含 texturestyle-info（合成） | ✅ 正常导出渲染 JPEG（20MB） |

崩溃证据（`~/Library/Logs/DiagnosticReports/Photos-2026-12-13-023828.ips`，两次）：`EXC_CRASH/SIGABRT`，栈顶 `-[_NUPipeline connect:to:]` ← `+[PIPhotographicStyle connectPhotographicStyleToPipeline:stylePipeline:primaryInput:adjustmentInput:assetMedia:isVideo:]` ← `buildLivePhotoPipeline`。即照片的实况风格管线在连接**视频**风格分支时断言失败——与 `live_photo_styles.rs` 头注释记载的线性缩略图缺失断言同源，发生在 texturestyle 分支。

附带量化（渲染 JPEG vs 原图逐像素差）：
- 原生组：全图 MAD 4.49、>8 灰阶像素占 6.0%（人脸区 4.15、阴影区 4.48）— 渲染管线确实生效（色调+质感综合偏移；灰阶差上限仅 19，满档颗粒的局部增量不显著，亮部区域本就低权重）。
- 3715 组（current/upgraded 静帧相同）：MAD 0.74、max 12 — 仅 JPEG 重编码噪声级，质感在该合成静帧上近乎 no-op（其 `texture_styles` 项无 PeopleData，质感作用域缺失）`[推断]`。

尚未取得（不影响结论）：脚本 `export` 动词只渲染静帧 JPEG、不给编辑版 MOV，故「视频帧是否被烘焙质感、导出时 MOV meta 是否被改写」仍 `[未验证]`；GUI 手点长按播放的观感跳变亦未做（同名多副本下资产选择不可靠）。但崩溃 vs 正常这条已足够定论（见 §6）。

## 6. Go / No-Go 初判

- **升级器原型：GO**。真实差异小且纯元数据化（+1 mebx 轨 +4 键），无需 auxv/分割网络，成本与风险都低（源样本字节不动、幂等、门禁与既有 `MovieStyleLevel` 一致）；且 §5 已证明缺轨时照片渲染会断言崩溃、补轨后（原生/合成）均正常——意义从结构对齐变为防崩溃必需。以独立 `feat/` PR 从研究分支挑代码回主线即可，不必再等真机门禁（GUI 观感项见 §5 末备注，可后补）。
- **提案 No-Go 分支（逐帧动态分割辅助轨）：不成立**。原生 MOV 无此类轨道；FSINC 语义部件蒙版只存在于静帧 HEIC（见 `iphone-18-pro-notes.md`），MOV 侧只有 256×192 的 sky/person/skin 三张低分 matte（两代相同）。视频帧质感若需分区，也是由这三张 matte + 逐帧元数据驱动，与 Styles 代次无关 `[推断]`，Step 2 可一并观察。

## 7. 交付物清单

- 本报告：`docs/research/live-photo-styles3-mov-20261213.md`
- 剖析工具：`tools/research/live_photo_moov_dump.py`（box 树、movie meta、逐轨 stsd/tref/tagc、mebx 首帧 bplist 解码）
- 原型代码（研究分支 `research/live-photo-styles3-mov`，未提交）：
  - `xdremux/rust/src/live_photo_styles.rs`：`movie_has_texture_tracks` / `upgrade_styled_movie` / `upgrade_with` / `rebuild_movie` 抽取
  - `xdremux/rust/src/pipeline.rs`：配对路径接线（Full 级、已带轨时升级）
  - `xdremux/rust/src/live_photo_styles_tests.rs`：新增 upgrade 单测
- 样本（不入 Git）：`test-media/sources/iphone-18-pro-live/`（7 组）、`test-media/p0-2-verify/IMG_3715.*`
