# Swift 独占功能的 Rust 全平台化研究

> 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见正文。

> 日期：2026-08-17。前置状态：iOS Swift 后端全链路打通并真机验证
> （`docs/validation/ios-device-20260816.md`、提交至 `73e9eaf`）。本文在
> v0.3.0 验证文档「Rust 全平台 Apple Photographic Styles 可行性研究」一节
> 的基础上，结合 iOS 移植的实现级认知重新评估，并给出可落地的架构与路线。

## 0. TL;DR

1. **核心洞察：渲染器不在我们手里，也不需要在手里。** Apple Photos 内含
   完整的 Styles/Portrait 渲染引擎；`styleData`/`disparity` 等数据只是喂给
   Photos 的"编辑起点"。因此非 Apple 平台的正确目标不是复刻渲染，而是写出
   **结构正确、语义起点合理**的文件，让 Photos 去渲染。
2. 上游 constrained solver 的优化目标函数依赖 Apple 原生 Neutrino 渲染
   （learn-node probe 逐轮渲染打分）--**这一步无法在非 Apple 平台复刻**；
   但上游同时存在 identity 生产路径（结构完整 + 中性起点，Photos 可实时
   调节），这是 Rust 全平台化的现实锚点。
3. Portrait 的可移植性**高于** Styles：深度解码/编码（zstd）、disparity
   数学、HEIF 图写入全部是纯计算；渲染同样由 Photos 完成。语义 matte 上
   person 类可用 MediaPipe 替代，skin/hair/teeth/glasses 无公开等价模型。
4. 结论：**可行，分 Tier 推进**。Tier 1（identity Styles + Portrait 主体）
   纯 Rust 可达；Tier 2（离线调优系数逼近原生观感）是可选研究项，不承诺
   等价。

## 1. 目标与非目标

**目标**：Windows/Android 用户无需 Apple 设备即可产出「Apple 生态可编辑」
的 Styles/Portrait HEIC（传到 iPhone/Mac 后 Photos 可编辑、可保存、可重开）。

**非目标**：
- 不承诺与 Apple 原生拍摄观感逐像素等价（上游自己都标 experimental）；
- 不在非 Apple 平台复刻 Neutrino/Vision 私有实现；
- 不改变现有 Rust 默认标准 HDR 路径（它已经是全平台的）。

## 2. Swift 独占面清单（2026-08 现状）

| 模块 | 行数 | Apple 专属依赖 | 非 Apple 可行性 |
|---|---:|---|---|
| ApplePhotographicStylesPipeline | 4681 | ImageIO/Vision/Neutrino render | 见 §3 分解 |
| ConstrainedPolynomialStyleDataProducer | 2262 | **learn-node 渲染 oracle**（IRLS 逐轮打分） | ❌ 原生版不可；✅ identity 版可 |
| PortraitConversionPipeline | 3782 | Vision person matte + zstd + ImageIO | 🟢 主体可（zstd/数学/写入）；matte 见 §4 |
| AppleSemanticSceneAnalyzer | 154+269 | Vision 私有 SPI（skin/hair/teeth/glasses/sky） | 🟡 person 可替代，其余无公开模型 |
| CoreImageRAW（Styles RAW DNG 输入） | 1244 | CoreImage RAW | 🟡 libraw-rs 可行，后置 |
| ISOBMFF/HEIF 图写入 | 2032 | 无（纯二进制） | 🟢 Rust writer 已有基础（gain map 路径） |
| OutputValidation | 375 | `_NUSemanticStyleProperties` | 🟡 结构校验可 Rust；语义校验仅 Apple |

Rust 侧现状（`xdremux/rust/src/`，10676 行）：ISOBMFF 读写（LHDR/UHDR
ISO gain map 图）、x265 静态编码、JPEG 解码、分类/EXIF。**没有**：HEVC
解码（标准路径靠 bit-exact 基图复制）、Styles/Portrait 图类型、语义
matte、zstd（Swift 侧已 vendor，Rust 有 zstd crate 等价物）。

## 3. Styles 阶段级分解（结合 iOS 移植的一手认知）

| # | 阶段 | Swift 做法 | 依赖 | Rust 方案 | 风险 |
|---|---|---|---|---|---|
| 1 | 基图/gain map 栅格解码 | ImageIO 解 HEIF | Apple 无关（libheif 同源格式） | vendor libheif+libde265（同 x265 模式）或平台 provider（Android MediaCodec / Windows HEIF 扩展） | 体积 +~5MB；解码一致性用 golden 校 |
| 2 | SceneBundle（§2 结构体约 40 个字段） | 纯数值：线性 P3 统计、GTC 拟合、headroom/exposure | 无 | 纯 Rust 数值模块；GTC/统计公式照移植 | 低；golden corpus 逐字段对齐 |
| 3 | 语义 mattes | Vision：person 公开，skin/hair/teeth/glasses/sky 私有 SPI | 私有 | MediaPipe multiclass selfie（person/skin/hair 类有）+ sky 模型；teeth/glasses 缺 | **行为不等价**，影响 matte 边界质量；Photos 端仍可编辑 |
| 4 | styleData 51,840B 布局 | Float16 系数块 | 无 | 纯 Rust（half crate）；上游有 identity SHA256 常量可做 golden | 低 |
| 5 | 系数求解（constrained） | IRLS + line search，**目标函数来自 learn-node 原生渲染** | Neutrino | ❌ 不可复刻 → Tier 1 用 identity 起点（上游已有 identity producer 与校验和）；Tier 2 用 Apple 设备离线采集 (系数,渲染) 对训练代理模型 | identity 起点 Photos 表现需验收；代理模型是研究项 |
| 6 | linearThumbnail / styledeltamap HEVC 编码 | VT tile（我们已在 iOS 进程内实现） | 无 | Rust x265 已有 tile/hvcC 基建；对齐参数（mono8tile/rgb4448tile 语义已文档化于 iOS provider） | 低-中：Apple Photos 对码流/色彩配置的接受性需逐项验收 |
| 7 | Styles HEIF 图写入（styleMetadata URI、dimg/auxl/cdsc、iprp 关联） | 纯 ISOBMFF | 无 | 扩展现有 `isobmff_write`（新增 item 类型与 iref 类别） | 低；结构靠 validator |
| 8 | 校验 | `_NUSemanticStyleProperties` 读回 51,840B | 私有 | Rust 结构 validator（box/尺寸/关联）；语义校验只在 Apple 端跑 | 结构级可信 |
| 9 | 最终验收 | Photos 导入/编辑/保存/退出/重开 | Apple 平台 | 文件可传回任一 Apple 设备验收；CI 无法自动化 | 流程性 |

## 4. Portrait 阶段级分解

| # | 阶段 | 依赖 | Rust 方案 | 风险 |
|---|---|---|---|---|
| 1 | rear.depth zstd 解压/重压 | 无（zstd 开源） | Rust zstd crate（与 Swift vendored 同库） | 无 |
| 2 | depth header/planes 解析 | 无 | 纯 Rust；诊断层 schema（`xdremux-portrait-depth-diagnostic-v1`）直接照移植 | 无 |
| 3 | disparity scale 标定 | 无（纯数学） | **先把标定做完**（候选已在 ~/Desktop/portrait-research-candidates 等验收）；公式落 Rust | 标定未收口是当前真正 blocker |
| 4 | person matte | Vision 公开 API | MediaPipe selfie segmentation（person 类等价性较好） | 边缘质量差异 |
| 5 | skin/hair/teeth/glasses matte | Vision 私有 SPI | 缺公开模型 → 降级策略：由 rank/hair plane（OPPO 数据自带）推 topology，缺的语义图允许省略？需对照上游 writer 是否全部必需 | **中-高**，需实验 |
| 6 | Portrait HEIF 图（disparity aux、matte 图、APP8/Apple 关联） | 无 | 扩展 Rust writer | 低-中 |
| 7 | 校验/验收 | 上游 validator + Photos 景深滑杆 | 结构 validator Rust 化；Photos 验收同上 | 流程性 |

## 5. 架构提案

```
┌─────────────────────────── Flutter ───────────────────────────┐
│  backend 选择：rust（全平台默认） / swift（Apple 平台，参考实现） │
└──────────────┬──────────────────────────────┬─────────────────┘
               │                              │
   ┌───────────▼───────────┐      ┌───────────▼────────────┐
   │ Rust portable core    │      │ Swift backend（现状保留）│
   │  styles/portrait 图写入 │      │  上游 v1.3.1 vendored   │
   │  SceneBundle 数值      │◄─────┤  + iOS in-process      │
   │  depth 编解码/标定数学  │golden│  providers             │
   │  identity styleData    │corpus│  = 参考 oracle          │
   └───────────┬───────────┘      └────────────────────────┘
               │ provider traits（Rust trait objects / FFI 回调）
   ┌───────────▼────────────────────────────────────────────┐
   │ RasterProvider：libheif(默认) | Android MediaCodec | WIC │
   │ SemanticMatteProvider：Vision(Apple) | MediaPipe(便携)    │
   │ AuxHevcEncoder：x265 静态（已有） | 平台硬编（可选）        │
   └─────────────────────────────────────────────────────────┘
```

要点：
- **Apple 平台双后端并存**：Swift 后端降级为"参考实现 + 高质量路径"，同时是
  golden corpus 生成器（macOS CLI 与 iOS 真机都能批量产出逐阶段 dump）。
- provider trait 与现有 `ConversionBackend` Dart 抽象对齐，非 Apple 平台
  capability 报告 provider 可用性，UI 自动降级（如 matte 缺 teeth/glasses 时
  的明确提示）。
- 分发红线：Rust 路径不调用任何私有 API（全部开源库 + 公开模型），可上架
  全平台商店；Apple 私有路径只存在于 Swift 后端（现状不变，侧载研究用）。

## 6. 分阶段路线（R 系列）

| 阶段 | 内容 | 产出 | 验收 |
|---|---|---|---|
| R1 | read-only 图清单：Rust 解析 Swift 产出的 Styles/Portrait HEIC，dump 全部 item/property/iref 关系 | `docs/research/styles-graph-inventory.md` + Rust 解析测试 | 对 5+ 样本枚举无缺失 |
| R2 | identity writer：Rust 写结构完整 + identity styleData 的 Styles HEIC | `--apple-styles-identity` 实验开关 | Rust 结构 validator + 传输 iPhone Photos 可编辑 |
### 修订说明（2026-08-18，R2 Photos 验收后）

R2 的 Photos 验收暴露了 R3 原计划的关键遗漏：**Photos 只接受 scaffold 基座**
（ImageIO 全量重写的文件），标准输出基座 + Styles 图不被接受。因此 R3 的
关键路径从「SceneBundle 数值对齐」改为「**scaffold 等价物**」——先搞清楚
scaffold 阶段对文件做了什么 Photos 必需的改动，再谈数值。

| 阶段 | 内容 | 产出 | 验收 |
|---|---|---|---|
| **R3a**（新） | **scaffold 差异精确定位**：对 scaffold 与其前置 base-hdr 做逐字节/逐 tile 对比，找出 Photos 必需的改动集合（候选：主图 ImageIO 重编码的 SPS/参数、MakerApple 写入、gain map 重打包）。工具：逐 tile hash 对比 + hvcC/SPS 解析 | scaffold-diff 报告 | 能解释 B（可用）vs C（不可用）的全部差异 |
| **R3b**（新） | **Rust scaffold 等价物**：在 Rust 转换流程里实现 scaffold 阶段——主图按需重编码（或验证 bit-exact 可行）+ sky matte 生成 + MakerApple 注入，产出「scaffold 化的标准输出」 | Rust scaffold 生成器 | 该基座 + graft 在 Photos 出现样式条 |
| **R3c**（原 R3） | SceneBundle golden 对齐：Swift debugDirectory 逐字段 dump vs Rust 数值模块 | golden corpus + 容差报告 | 数值容差达标 |
| R4 | 便携 matte（MediaPipe）+ Vision 对照 | matte 等价性报告 | 定量差异 + Photos 对比 |
| R5 | Portrait 主体（等候选验收） | Rust research 路径 | Photos 景深滑杆 |
| R6 | 端到端 capability | 全平台实验开关 | 人工验收 |

依赖关系更新：**R3a 是 R3b 的前置**（先定位再实现）；R3b 是「Rust 全平台
Styles」的真正咽喉；R3c 可以与 R3a/b 并行（不依赖 scaffold 结论）。

## 7. 风险与红线

1. **观感不等价是本质的**：非 Apple 平台 matte/系数起点不同，最终编辑观感
   会差；卖点必须是「可编辑」而不是「与原生一致」。文案与 capability 命名
   都要体现（如 `styles-editable` 而非 `styles-equal`）。
2. **私有协议逆向边界**：Rust 路径只实现「已观察的字节布局」的写读，不反
   编译 Apple 代码；布局知识来源是上游开源 Swift 实现与其文档（合法同源）。
3. **模型许可**：MediaPipe 模型（Apache-2.0）与 sky 模型许可需逐一确认后
   入库。
4. **上游演进**：vendored v1.3.1 已落后上游 v1.4；Rust 化会放大漂移成本，
   建议把「上游同步」与「Rust 移植」共用同一份阶段接口文档（R1 产出兼作
   同步 diff 基准）。
5. **不做的事**：不承诺 Windows/Android 输出与 Apple 设备输出的 bit 级一致
   （HEVC 编码器不同即不可能）；不用代理模型冒充原生渲染写进默认路径。

## 8. 与现有计划的关系

- 该方向对应 `next-phase-plan.md`「暂缓：GPU 编码、增量转换、Apple 特性」
  中 Apple 特性的解冻；建议作为 v0.4.x 研究线立项（R1-R3 可在 v0.3.1 期间
  穿插）。
- Portrait 候选验收（用户侧）仍是 Portrait 一切路线的前置。

---

## 附录 A：R3a scaffold 差异定位报告（2026-08-18）

样本：`src/IMG20240302184556.heic`，CLI `convert --apple-photographic-styles --debug-dir`。
对照：`base-hdr-before-semantics.heic`（标准输出基座）vs `semantic-scaffold-before-styles.heic`（scaffold 产物，加 styles 前）。

### A.1 scaffold 相对 base 的全部结构差异

| # | 差异 | base | scaffold | 备注 |
|---|---|---|---|---|
| 1 | **主图 tile 位深** | 10-bit HDR（pixi [10,10,10]） | **8-bit SDR**（pixi [8,8,8]） | scaffold 主图被 ImageIO 重编码为 8-bit SDR |
| 2 | **增益图 tile 位深** | 10-bit（pixi [10,10,10] 共享） | 10-bit（独立 hvcC） | 也重编码（tile MD5 不同） |
| 3 | **主图 SPS** | Main10-ish | Main 8-bit | 逐字节不同 |
| 4 | **auxC 属性** | 无 | `urn:com:apple:photo:2020:aux:semanticskymatte` | 绑主 grid + tile 1 |
| 5 | **sky matte item** | 无 | hvc1 2016×1728 mono 8-bit，56,020 B | auxl → [主grid, tmap] |
| 6 | **mime/XMP item** | 0 个 | **2 个** | 59=日期 XMP→主grid+tmap；61=semanticSegmentationMatte XMP→sky matte |
| 7 | **clli 属性** | 无 | 有（content light level） | 绑主 grid |
| 8 | **Exif** | 15,396 B 完整 | 1,132 B 精简 + **MakerApple** | scaffold 重写 Exif 并注入 MakerApple |
| 9 | **MakerApple** | 无 | 有（flag bplist `{0:1,1:0,2:0,3:1,4:1,5:1,6:4,7:0}` + UUID tag43） | Photos 识别的关键嫌疑之一 |
| 10 | **item id 命名空间** | 10000+ | 小号（1-79） | ImageIO 风格；R2 已证非门槛 |
| 11 | **Exif hidden** | false | true | |
| 12 | **colr transfer** | 2（未指定） | 9（BT.2020） | |

### A.2 styles 阶段在 scaffold 之上又加什么（scaffold → identity）

- +1 grid（delta tiles grid 10109）
- +31 hvc1 tile（delta tiles + linear thumbnail）
- +1 `uri ` item（style metadata bplist）
- +3 auxl：sky matte(10077)、delta grid(10109)、linear thumb(10110) 均 → [主grid, tmap]
- +2 cdsc：XMP(10078)→sky matte；style(10111)→[主grid, tmap]
- **-1 mime**：日期 XMP 被 styles 写器丢弃（只剩 matte XMP）
- id 命名空间回到 10000+（styles 写器是自研非 ImageIO）

### A.3 R3b 实现清单（Rust scaffold 等价物必须做的）

1. **主图转 8-bit SDR 重编码**：HDR 10-bit → SDR 8-bit + 保留/重编码 10-bit 增益图。这是最大工作面（需要 HEVC 编码器）。
2. **sky matte 生成 + 编码**：auxC `semanticskymatte` + auxl 接线 + 2016×1728 mono HEVC。
3. **2 个 XMP mime item**：日期 XMP（CreateDate/ModifyDate/DateCreated）+ semanticSegmentationMatte XMP（Version=65536）。
4. **clli 属性**。
5. **MakerApple 注入**：flag bplist + UUID（tag 43）。
6. Exif 精简重写。

### A.4 悬而未决（需 Photos 实证收敛）

- 以上 12 项里**哪些是 Photos 的硬门槛、哪些可省**？R2 已证 id 命名空间（10）不是。需逐个做「scaffold 化标准输出 + graft → Photos 验收」二分。
- 候选优先级：主图 8-bit SDR（1）＞ MakerApple（9）＞ sky matte auxC（4/5）＞ XMP（6）＞ clli（7）＞ Exif（8/11/12）。
- 验证手段：Rust 侧做「scaffold 化」的最小增量改 writer，逐项叠加后送 Photos 验收。

## 附录 B：R3b 实现记录（2026-08-18）

`xdremux-conformance scaffold` 已落地（tests/conformance/src/scaffold.rs），
纯 Rust 把标准输出改写为 scaffold 等价物，**不重编码像素**：

- 主图 grid 补 pixi [8,8,8] 声明（码流本来就是 8-bit SDR 透传）
- 主图 tile 补 clli 绑定；gain grid pixi 改 mono [8]
- sky matte：全零 matte（R4 换真分割）→ x265 mono HEVC 单帧 + auxC
  semanticskymatte + auxl→[primary,tmap]
- 2 个 XMP mime：dates（从 Exif 提取 DateTime 转 ISO）+ matte version
- Exif 注入 Apple MakerNote（tag 0x927c）："Apple iOS\0\0\x01" 头 + tag43
  随机 UUID + tag84 flags bplist（91B 逐字节复制 golden）；源有 OPPO
  MakerNote 时就地替换（死空间），无则 TIFF 插入 + 全 offset fixup
- Exif item 标 hidden

**修正 A.1**：主图码流实为 8-bit SDR（源透传），pixi [10,10,10] 是声明
与内容不符；scaffold 的「重编码」产出内容同为 8-bit SDR，故 R3b 略过重编码。

验证链：convert → scaffold → graft-styles → validate-apple 全绿
（isoGainMap + semanticStyleProperties + styleData 51,840），sips 可解码。

**Photos 验收（2026-08-18）：通过** ✅ —— 纯 Rust 全链路产物
（R3b-rust-scaffold-grafted.heic）在 Mac Photos 编辑界面出现样式条。
「scaffold 化标准输出 + graft」路线成立，Rust 全平台 Styles 的基座
门槛已跨过。剩余到「Rust 原生 Styles」（无需 golden oracle）的唯一
大块是 R3c：Rust 侧生成 SceneBundle/styleData（identity 起点即可，
golden 的 identity-fallback-style-data.f16.bin 证明 Swift 侧也有此
路径）。

## 附录 C：R3c 实现记录（2026-08-18）

`xdremux-conformance styles`（tests/conformance/src/styles_native.rs）：
纯 Rust 原生生成完整 Styles 载荷，**零 golden 依赖**。链路：
convert → styles（内部先 scaffold 再装 styles 载荷）。

解剖 golden 后的原生生成物：
- styleData：固定 identity 模式（864 块 × 30 f16，块内 [3,7,11]=1.0），
  两个 golden（macOS identity / iOS constrained）同为 864 块 → 常量生成
- style-metadata bplist：自研极简 bplist writer（bplist.rs）；固定字段
  （0=15/f=32/e=32/4=4.0/5=2/2=true/k=false/g=1278226536/j=1.0/"3"516B
  原样嵌入）+ 参考值字段（i/h/6 stats/c/d LUTs —— 照片相关，精确计算需
  图像解码，当前嵌入 golden 参考值，TODO）
- delta map：6×5 grid（输出 0.703×主图，仅在 4096×3512 验证）× 512²
  neutral tile（嵌入 golden 的 155B IDR + 113B hvcC，内容中性固定）
- linear thumbnail：1/4 分辨率**黑帧占位**（Rust 无 HEVC 解码器，只影响
  样式选择器预览，未验证对门槛的影响）
- styles 阶段 sky matte：嵌入式 VT 编码零 matte（见下）

**关键排障：x265 mono 流被 ImageIO 辅助数据路径拒绝**（hvcC 与码流须
同时 golden 一致；单独替换任一半都不认）。解法：用上游 VT encoder
helper（mono8）离线编码全零 matte 一次，嵌入 1,046B 流 + 102B hvcC 为
常量（`styles_consts.rs`），ImageIO `SemanticSegmentationSkyMatte` 查询
通过。x265 路径保留为 XSCAFFOLD_X265_MATTE=1 诊断回退。

验证：validate-apple 全绿（isoGainMap + semanticStyleProperties +
styleData 51,840）+ ImageIO image/skyMatte 均可解码 + R3b 链回归通过。
待办：Photos 验收 R3c-rust-native-styles.heic。

**遗留风险清单**：864 块数与 delta grid 0.703 比率仅在 4096×3512 验证；
c/d/i/h/6 为 golden 参考值（其他照片观感可能偏差，门槛影响未知）；
linear thumbnail 为黑帧。

## 附录 D：R3c Photos 可调节性二分（2026-08-18）

现象：R3c 初版导入 Photos 有风格条但**调节无效**。三文件二分：
- test-F（纯 golden）：可调 ✓
- R3b（rust scaffold + golden 载荷）：可调 ✓
- R3c（全原生）：不可调 ✗

结构件逐一排除（全部逐字节等于 golden）：delta grid 载荷
（`000004050b4009a6`）、uri item infe/payload、bplist、styleData、
delta tiles。剩余嫌疑 = linear thumbnail（黑帧占位）与 styles 阶段
sky matte（零 matte）。

变体二分（env hooks XSTYLES_LINEAR_STREAM/HVCC、XSTYLES_SKY_STREAM/HVCC）：
- A 真缩略图 + 零 matte：**可调** ✓
- B 黑缩略图 + 真 matte：不可调 ✗
- C 双真：可调 ✓

**结论：Photos 的风格调节管线依赖 linear thumbnail 的真实内容**
（它充当风格重算的基底）；零天空 matte 不挡调节（仅影响天空分区
精度，A 可证）。

修复（v2）：macOS 侧 `sips` 解码主图 → 1/4 缩放 → VT encoder
（rgb4448）→ 容器格式（单 length-prefixed IDR）。validate-apple +
ImageIO 全绿。

**跨平台含义（重要）**：linear thumbnail 不是根本性障碍——产品管线里
源图本来就是解码态，缩略图 = 源像素缩放 + x265 编码即可，无需新增
解码器。只有 conformance 工具（文件到文件）才需要平台解码辅助。
语义注意：v2 缩略图是 gamma sRGB 而非真 linear-light，功能上够用，
影调精度偏差待观察。

另修复：scaffold/styles 输出 ipma 条目重复 bug（build_output 把
extra 链接到源条目，调用方传了全量克隆 → 335 条 vs golden 108；
改为 base_override + 仅新条目）。ImageIO 一直容忍，但属规格不符。

## 附录 E：R4 便携 matte 实现记录（2026-08-18）

**编码侧重大发现**：R3c 时「x265 mono 流被 ImageIO 拒绝」的结论错了——
真因是 scaffold/styles_native 把 x265 的 **annex-B 流直接写进 mdat**
（主转换流程走 `drop_parameter_nals` + `hevc_byte_stream_to_length_prefixed`，
这两处漏了）。修正后 x265 mono（和 420 gray）matte 都被 ImageIO 辅助数据
路径接受，嵌入式 VT 常量降级为诊断回退（XSCAFFOLD_VT_MATTE=1），
matte 尺寸恢复照片派生（pw/2 × ph/2）。**matte 编码跨平台问题就此闭合。**

**分割侧**：`sky-matte` 子命令 = SegFormer-B0（ADE20K，class 2=sky，
Xenova fp32 ONNX，hf-mirror 下载，模型不进 git）+ ort crate
（load-dynamic 挂系统 libonnxruntime，brew 安装）。
tract 0.21/0.22 均失败（量化版 bias-add 分析挂；f32 版 run 段错误）——
纯 Rust ONNX runtime 暂不可行，R6 打包时需决策（ort 动态库各平台分发
或换模型/换 runtime）。

**精度**：对验收照片，SegFormer matte vs Apple Vision golden matte
IoU = 0.80@th32 / 0.85@th64 / 0.95@th128（NN resize 粗对齐，实际更好）；
天空占比 32.7% vs 29.0%，均值 69 vs 67。

**接线**：XSCAFFOLD_MATTE_RAW / XSTYLES_SKY_RAW 环境变量接受 raw gray8
位图（half-res）→ x265 mono 容器格式。R4 全链（真 SegFormer matte +
真 linear thumbnail）validate-apple + ImageIO 全绿，matte 可回读。
待 Photos 验收 R4-realSkyMatte-styles.heic（重点观察天空分区的风格
调节是否生效——零 matte 时天空相关调节应无感，真 matte 应有变化）。

## 附录 F：R5 阶段 3 收口（2026-08-18）

**验收结论**：18 个标定候选（5 照片 × p20/p50/p80/uniform-0.005）在 Mac
Photos 全部出景深滑杆且调节有效 → Photos 对 disparity scale 宽容度高，
scale 只影响 f 值映射与虚化曲线陡度。

**决策（用户确认）**：与上游行为对齐——**透传源 depth 头内嵌的
rankDisparityScale（0x18）**；内嵌值缺失/非法时用 **p50 物理公式兜底**
（scale = focalLength × stereoBaseline / (internalDisparity ×
objectDistance)，焦点窗口中位 rank）。p50 在三候选中物理意义最稳
（焦点窗口中位 → 焦平面）。

**Rust 落地**：`xdremux-conformance portrait-depth`（portrait_depth.rs）——
PortraitDepthDiagnostics.swift 的完整移植（schema
xdremux-portrait-depth-diagnostic-v1），新增 `calibration.decision` 字段
（passthrough / calibrated-p50 / unavailable）。container.rs 新增
`extract_tail_entry` / `tail_entry_names` 公开 API；zstd 解压用 zstd
crate（bundled C build，无系统依赖）。

**待验证**：本机没有含 rear.depth 的人像样本（20260807 源片已不在），
需要用户提供一张 OPPO 人像照片做 Rust vs Swift 诊断对等验证。

## 附录 G：R5 标定验证（2026-08-18，用户提供原片后）

两张 OPPO 人像原片（IMG20260807151235 / 212931）Rust 诊断结果：
- classification = **rear-v4-zero-quantization**（内嵌 scale=0 不可用，
  走 p50 兜底 —— 这正是当初需要标定研究的原因）
- src.image 全尺寸 4096×3072（config canvas 只是 900×1200 预览坐标系，
  焦点坐标在全尺寸空间 —— 移植时修了这个映射 bug）
- p50 scale：0.005199 / 0.004682
- **p20/p50/p80 候选值几乎相同**（焦点窗口 rank 分布集中）→ 解释了
  用户在 Photos 里「四个变体效果差不多」：候选本来就彼此接近，
  uniform-0.005 也落在同一量级。Photos 宽容性结论不变，但变体间
  差异本就很小。

决策逻辑验证通过：零量化 → calibrated-p50 兜底路径正确触发。
（与 Swift 诊断的逐字段 parity 未跑——Swift 侧跑诊断需构建 macOS
wrapper 测试目标，移植为逐行对照 + 数值合理性已确认，可选补验。）

## 附录 H：R5 Portrait 图写入（2026-08-18）

**`xdremux-conformance portrait <src.heic> <base.heic> <out.heic>`**：纯 Rust
把 Portrait 图（disparity aux + 5 matte + Apple sidecars）装到标准转换输出上。

解剖 golden（Swift 产物、Photos 已验证）后的原生实现：
- **disparity**：rank plane -> `near - pow(rank/255, exp) × span`（span=255×
  scale，零量化源用 p50 兜底标定）-> 线性量化 u8 + apdi FloatMin/Max（ImageIO
  f16 存储等价）；1024×768 x265 mono，auxC `urn:mpeg:hevc:2015:auxid:2`
- **REND**：golden 模板（167 记录）+ 7 动态记录（XHLRB 恢复公式：
  activation = clamp(0.02+0.17·focusNorm+0.04·headroomNorm+0.02·lux)·nearBoost
  /0.25 的完整链条）+ 0x01c5 headroom（LHDR floats[17] log2）
- **XMP**：disparity XMP（设备标定块内嵌 + apdi min/max + REND b64 +
  SimulatedAperture=config fNumber）；matte XMP 模板 ×5
- **matte**：OPPO portrait plane 双线性 ×2 -> portraiteffectsmatte + skin/
  teeth/glasses 占位；hair plane -> hair matte（Swift 用 Vision 语义 matte +
  OPPO plane 做先验融合；便携语义 matte 是 R4 分割器的后续工作）
- **ipma 重复 bug 修复**：iinf 必须带全量条目（首版只写了新增 13 条）

**ImageIO 主 XMP 合并机制（本次最大发现）**：ImageIO 只把**一个** mime XMP
合并进主图元数据——Rust 转换器自带的 hdrgm-xmp mime（cdsc→primary）就是那
一个，单独新增 main-XMP mime 项（无论 cm=0/cm=1、idat/mdat、iinf 位置）都会
被忽略。**解法：把 mwg-rs Focus 区域直接合并进 hdrgm-xmp 载荷**。golden 之所以
有效，是因为 ImageIO 写入时把 Focus XMP 作为主图元数据序列化（我们转换输出
里的 hdrgm mime 项占了同一个槽位）。

验证：validate-portrait（xdremux-portrait-validation-v2）两张全过（passed、
focusXMP、disparity、aperture=9）；ImageIO 探针 focus=true + disparity aux=true。
待 Photos 景深滑杆验收：R5-rust-portrait-151235/212931.heic。

## 附录 I：R5 Photos 滑杆缺失排障（2026-08-18）

第一版 validate-portrait 全过但 Photos 不出景深滑杆。对照 golden 排查：
**缺 Apple 人像标记元数据**--Swift 管线在空白载体阶段写入：
1. Exif CustomRendered (0xA404) = 9（golden 布局 type 5/count 1）
2. Apple portrait MakerNote（58 条目，含 AFMeasuredDepth 等；两张 golden
   仅 tag 56 不同且都被 Photos 接受 -> 模板原样嵌入不逐照片打补丁）

实现：patch_exif_portrait_markers（字节序自适应 TIFF 原地改 0xA404 +
复用 scaffold 的 inject_maker_note 注入 2012B 模板）+ Exif iloc 重指到
mdat 追加的新载荷。注意 OPPO Exif TIFF 是 II 小端。

## 附录 J：R5 深度图方向修复（2026-08-18）

用户反馈：滑杆出现、可拖，但虚化区域形状 90° 翻转。

几何分析：
- OPPO 源主图 3244×5444 **烤制竖向**（Exif orientation=1）
- 深度 rank plane 1024×768 **横向传感器帧**（与 tail src.image 4096×3072 对齐）
- golden 管线的做法：主图换成 src.image 横向帧 + Exif orientation=6（ImageIO
  读出 disparity aux Orientation=6 与主图一致）——深度天然对齐
- 我们沿用 OPPO 竖向主图 → 深度差 90°

修复（v1 近似）：检测主图竖/深度横时，把 disparity 与全部 matte 旋转 90°CW
（orientation-6 语义：new(x,y) = old(y, h-1-x)），焦点 XMP 坐标同步变换
((nx,ny)→(1-ny,nx))，AppliedToDimensions 用主图帧。

**已知残余近似**：传感器帧 4:3 vs 主图高分辨率裁切 0.596 宽高比，aux 被
Photos 拉伸到主图尺寸时横向有 ~13% 错位（边缘明显、中心区基本正确）。
彻底修法 = 换 src.image 横向帧为基座（对齐 golden 管线，需解码重编码主图，
R5 后续工作）。

## 附录 K：R5 水印/超分照片的几何对齐（2026-08-18）

两张验收照片几何不同：
- 212931：主图 3072×4096 = 全画幅 4:3 旋转 → 纯旋转对齐即完美（已验收）
- 151235：主图 3244×5444（比例 0.596，带 watermark.* 尾条目）= 水印/超分
  编辑模式，主图与传感器帧之间另有缩放/裁切 → 纯旋转后「完全偏离」

修法：aux 从「旋转」升级为「旋转 + 按主图宽高比双线性重采样」（全画幅
线性映射假设：Photos 把 aux 线性拉伸到主图尺寸，aux 预先重采样到主图
比例后内容映射全程一致；对 4:3 照片是 no-op）。crop.region 条目（20B
floats）实测为全画幅标记（4096×3072），不含实际裁切矩形，暂不依赖。
若水印模式实为「中心裁切 + 加条」，此近似仍会偏——待用户验收反馈。

## 附录 L：R5 水印外框几何（2026-08-18）

用户澄清：151235 的水印是「四周加一圈外框」（非缩放）。
watermark.master.params float[1615..1618] = (86, 674, 3158, 4770)：
86+3158=3244=主宽、674+4770=5444=主高 → 内容区矩形（左右 ~86px、
一侧 674px 白边）。比例重采样修法（附录 K）不成立，已替换为：
- aux 画布 = 主图帧（半尺寸）
- 内容区 = 旋转 + 重采样到内容矩形（框架内线性映射假设）
- 外框区域：disparity=0（最远/全糊，白边糊掉合理）、matte=0
- 焦点 XMP 坐标同样经内容矩形映射
解析器对 watermark.master.params 做启发式四元组搜索
（x+w≈主宽 && y+h≈主高），无水印照片自然走全画幅路径（212931 回归不变）。

## 附录 M：内容区映射 stretch→cover 修正（2026-08-18）

附录 L 的内容区重采样仍是拉伸（用户指出「还是拉伸了，很奇怪」）。
正确模型：**cover（等比 + 居中裁切）**。依据：3244×5444 画布 ≈ 9:16，
是「全屏比例」拍摄模式——传感器 4:3 帧等比放大后**居中裁窄**到内容区
比例（0.662，左右各裁 ~5.9%），再加水印白框。传感器 4:3 与内容 0.662
之间是裁切关系不是拉伸关系。
place() 改为：cover_crop（等比 + 中心窗）→ resample 到内容矩形 →
画布 pad。焦点坐标同步 cover 映射（居中窗 + 外框平移）。
212931（全画幅 4:3）路径不变。

## 附录 N：水印矩形 = 角点四元组（2026-08-18）

用户指出照片本身仍是原始 4:3。重读矩形：(86, 674, 3158, 4770) 是
**角点 (x0, y0, x1, y1)**：x1-x0=3072、y1-y0=4096 = 传感器帧原尺寸，
边框对称（左右各 86、上下各 674）——照片 **1:1 像素原样居中**，
零裁切零缩放，水印文字在底部留白区。cover（附录 M）与 stretch
（附录 L）都被否定；正确映射 = 纯平移放置。
watermark_content_rect 返回改为 (x0, y0, x1-x0, y1-y0)，下游 place()
机制不变（等比 cover 在 4:3==4:3 时自然退化为无裁切）。

## R5 验收记录（2026-08-18，用户 Mac Photos 手动验收）

- **R5-rust-portrait-212931.heic**：✅ 景深滑杆 + 虚化对齐（头发边缘
  精度为 v1 已知局限，OPPO plane 上采样 vs Vision 语义分割）
- **R5-rust-portrait-151235.heic**：✅ 景深滑杆 + 虚化对齐（水印外框
  几何经附录 N 修正后通过）

**R5 里程碑达成**：纯 Rust 从 OPPO 人像源（rear.depth + 水印 tail）到
Photos 可调景深的完整链路。全程排障链：标记元数据（CustomRendered=9 +
MakerNote）→ aux 旋转（烤竖主图 vs 横向传感器帧）→ 水印外框几何
（stretch/cover 均被否定，最终 = 角点矩形 + 纯平移，照片 4:3 原样居中）。

v1 已知局限（不挡里程碑）：
1. 头发/皮肤 matte = OPPO plane 上采样（Swift 版为 Vision 语义分割 +
   边缘引导融合）；后续可用 R4 分割器或边缘引导上采样提升
2. aux 与主图的比例映射假设全画幅线性/平移（对已知两种模式精确：
   全画幅旋转、水印对称外框；其他水印/裁切变体未验证）
