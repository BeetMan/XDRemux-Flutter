# 研究 04：Apple 实况照片 `.mov` 的 Styles 3 伴随轨逆向与升级

> **建议分支**：`research/live-photo-styles3-mov`
> **建议 Worktree**：`git worktree add ../wt-live-styles3-mov -b research/live-photo-styles3-mov dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **上游对照**：`21Z121Z1/XDRemux` PR #99（`678ea4d9` Live Photo Styles metadata）、#116–#117（`5d8b2083` / `b7d97bad` Live Photo De-LTM / HLG / encode quality）
> **样本前置**：需 2–3 组 **iPhone 18 Pro（iOS 27 GM 正式版）**实拍的 Styles 3 实况照片（`HEIC + MOV` 原件，包含人像与非人像各至少 1 组）

---

## 1. 问题与目标

当前 `v0.5.0` 的 `xdremux_pair_apple_live_movie`（[pipeline.rs](../../../xdremux/rust/src/pipeline.rs#L837-L905)）与 [live_photo_styles.rs](../../../xdremux/rust/src/live_photo_styles.rs) 行为如下：
- 静帧升级为 Styles 2 / Styles 3 后，如果原 `.mov` 没有 `styl` / `smartstyle` 伴随轨，会按 **Styles 2 规范**补写风格伴随轨；
- 如果原 `.mov` 已经带 Styles 2 伴随轨（例如 `IMG_3715.mov`，iPhone Air 拍摄），则**原样字节级保留**。

尚未回答的关键问题：
1. iPhone 18 Pro（iOS 27 GM）拍摄的 **Styles 3 原生实况 `.mov`**，在 QuickTime 轨道结构、定时元数据（`mdta` / `styl` / `smartstyle`）或辅助视频轨（如逐帧人物/皮肤遮罩、质感参数）上，相比 Styles 2 实况 `.mov` 多了什么？
2. 当用户把一张「Styles 2 实况升级为 Styles 3」或「OPPO 动态照片转成带 Styles 3 的 Apple 实况」导入 Apple「照片」并调整**柔肤 / 光晕 / 胶片 / 颗粒**后，**长按播放实况视频帧时，新调的纹理/颗粒是否同步作用在视频上，还是静帧与视频帧出现观感跳变**？

## 2. 已有基础与证据

- 仓库现有 MOV 风格轨代码：[live_photo_styles.rs](../../../xdremux/rust/src/live_photo_styles.rs)、[live_photo.rs](../../../xdremux/rust/src/live_photo.rs)。
- 已有 Styles 2 实况样本：`/Volumes/MacData/XDRemux/test-media/p0-2-verify/IMG_3715.HEIC` + `IMG_3715.mov`（iPhone Air）。
- 上游已有 PR #99（Live Photo Styles 元数据）与 #116–#117（De-LTM / HLG 视频观感），可对照结构差异。

## 3. 分步研究计划

### Step 1：采集并剖析 iPhone 18 Pro GM 原生 Styles 3 实况样本
1. 采集 3 组未编辑原件（`HEIC + MOV`）：① 人像 + 默认标准风格；② 人像 + 开启柔肤/胶片风格；③ 无人风景。
2. 编写隔离剖析脚本（放在研究分支 `tools/` 下，不混入生产 crate），逐 box 对比 Styles 2 (`IMG_3715.mov`) vs Styles 3 (iPhone 18 Pro `.mov`) 的 `moov` 树：
   - 轨道数量、handler type（`vide` / `soun` / `meta` / `auxv`）、codec 4cc、分辨率与色彩描述（`colr`）；
   - `udta` / `meta` / `keys` / `ilst` 中新增的 `com.apple.quicktime.*` 键值；
   - `styl` / `smartstyle` 样本载荷的 bplist/二进制 schema 差异（版本号、纹理字段、颗粒种子）。

### Step 2：黑盒编辑行为对照实验（macOS 27 / iOS 27「照片」）
1. 将当前 `IMG_3715_iso.pvt`（静帧已升 Styles 3，MOV 保持 Styles 2 原样）与原生 iPhone 18 Pro Styles 3 实况一起导入 Apple「照片」。
2. 两张都拉满「柔肤」与「胶片 + 颗粒」，观察：
   - 静帧界面与按住播放实况时的画面切换是否一致；
   - 保存修改后导出，查看「照片」对 `.mov` 及 `.aae` 做了哪些修改。

### Step 3：最小升级器原型（仅当发现真实差异时）
- 若 Styles 3 `.mov` 仅需升级元数据轨（如 `smartstyle` 版本/纹理键）即可联动视频帧质感，在 `research/live-photo-styles3-mov` 中原型化升级函数并在真机验证回读。
- 若 Styles 3 `.mov` 依赖逐帧动态分割辅助视频轨（高成本），则评估是否只需维持「静帧 Styles 3 + 视频 Styles 2 风格色调联动」并在文档中明示边界。

## 4. Go / No-Go 退出标准

- **Go**：证实 Styles 3 `.mov` 可通过纯元数据/静态辅助轨无损升级，且在 iPhone / macOS「照片」中播放实况时与静帧质感一致、无黑屏或丢失实况。
- **No-Go / 边界定论**：若视频帧质感强依赖逐帧神经网络辅助视频轨（无法在无 GPU 实时分割下廉价伪造），或 Apple「照片」本身对 Styles 2 MOV + Styles 3 静帧已能无缝平滑播放，则正式记录结论，不盲目增加复杂度。

## 5. 分支与交付物

- 研究代码仅提交到 `research/live-photo-styles3-mov`。
- 交付 `docs/research/live-photo-styles3-mov-YYYYMMDD.md`（`moov` 轨道差异表、Photos 实测录像/截图对比与定论）。
