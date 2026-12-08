# Apple HEIF 图清单（R1）——Styles/Portrait 输出相对标准输出的结构差异

> 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见正文。

> 日期：2026-08-17。Rust 全平台化研究的第一阶段产出（路线见
> `rust-crossplatform-applefeatures-20260818.md` §6）。
>
> 方法：`xdremux-conformance dump`（Rust，结构化）+ `heif_graph_inventory-20260817.py`
> （Python，auxC URN / iprp 明细）。样本：
> - 标准：`~/Desktop/src/out/IMG20240302184556.heic`（macOS Swift 标准输出；
>   Rust 输出同构，仅 hvc1 数不同）
> - Styles：iOS 真机输出 `IMG20260802184556_iso.heic`（Swift 后端 + Styles）
> - Portrait：macOS 研究候选 `IMG20260807212930.portrait-research-p50.heic`

## 1. 基线：标准 ISO HDR 输出（Rust 已会写）

| 组成 | 值 |
|---|---|
| item 类型 | Exif×1、grid×2（主图 + tmap）、hvc1×N（主图 tiles + gain map tiles）、tmap×1、mime×1（hdrgm XMP） |
| auxC URN | `urn:iso:std:iso:ts:21496:-1`（唯一） |
| iref | auxl(tmap→主图)、cdsc(Exif/XMP→主图)、dimg(grid→tiles) |
| brands | heic/mif1/tmap/MiHE/miaf/MiHB |

## 2. Styles 增量（Swift 后端产物 vs 基线）

| 组成 | 增量 | 说明 |
|---|---|---|
| item 数 | 77 -> 111（+34） | |
| `i styleMetadata` item | **+1**（URI 类型） | URN `tag:apple.com,2023:photo:metadata:styles`；关联 51,840B styleData（bplist 载荷） |
| mime item | +1（隐藏） | 与 styleMetadata 配对（待 R1 收尾枚举 content type） |
| grid item | +1（2->3） | 第三个 grid：styledeltamap 的 tile 网格 |
| hvc1 | +32 | styledeltamap tiles + linearthumbnail tiles |
| auxC URN | +3 | `tag:apple.com,2023:photo:aux:styledeltamap`、`tag:apple.com,2023:photo:aux:linearthumbnail`、`urn:com:apple:photo:2020:aux:semanticskymatte`（语义天空 matte 也进文件） |
| iref | auxl×3 新增 | 三个 aux 图（deltamap/linearthumb/skymatte）挂到主 grid |

**Rust writer 需要新增**：URI item 类型（`i` + styleMetadata URN）、三个 Apple
auxC URN 常量、第三 grid 组装、对应 auxl 关联；均为现有 `isobmff_write`
的模式化扩展。

## 3. Portrait 增量（研究候选 vs 基线）

| 组成 | 增量 | 说明 |
|---|---|---|
| mime item | **+7**（隐藏，奇数 id 与 hvc1 成对交替） | 全部为 `application/rdf+xml` XMP 描述：每张 aux 图（matte/disparity）配一个 mime 描述项；其一为焦点区域 XMP（mwg-rs Focus Region，`PortraitConversionPipeline.swift:1148`） |
| auxC URN | +6 | `urn:com:apple:photo:2018:aux:portraiteffectsmatte`、`2019:aux:semanticskinmatte`、`semantichairmatte`、`semanticteethmatte`、`2020:aux:semanticglassesmatte`、**`urn:mpeg:hevc:2015:auxid:2`**（MPEG 标准 depth/disparity aux id） |
| hvc1 | 少 6（66 vs 72） | 主图尺寸/tile 数不同所致 |
| iref | auxl 多组 | 每张 matte + disparity 挂主图 |

**Rust writer 需要新增**：6 个 auxC 常量（5 个 Apple 私有 + 1 个 MPEG 标准）、
matte/depth aux 图组装；disparity 数据本身走 `auxid:2` 标准 HEVC aux 通道。

## 4. 关键结论

1. **图结构全部可静态枚举**：没有动态/条件性 box 结构；三类文件共享同一
   `meta` 骨架（hdlr/dinf/iloc/iinf/pitm/iprp/idat/iref），差异集中在
   iinf 条目与 auxC URN 集合。
2. **Styles 的私有性在"内容"，不在"结构"**：styleMetadata 的 51,840B
   bplist 与 solver 系数是私有协议；HEIF 图本身是普通 ISO 结构。Rust 复刻
   写入没有结构障碍。
3. **Portrait 大量复用公开标准**：disparity 用 MPEG auxid:2，matte URN 是
   Apple 公开可发现的常量（ImageIO 可读回）。可移植性判断再次得到确认。
4. **基线能力已就绪**：Rust writer 已处理 grid/tmap/hvc1/auxl/cdsc 全套，
   增量是"再来一遍"的模式工作，预估 Styles 图写入 ~2-3 天、Portrait
   ~2 天（含测试）。

## 5. styleMetadata bplist schema（identity 样本，2026-08-17 dump）

macOS 生成命令（也适用于任意样本，为 R3 提供 golden 源头）：

```bash
PATH=/opt/homebrew/bin:/usr/bin:/bin:$PATH \
<upstream-checkout>/.build/debug/xdremux convert \
  --input <sample.heic> --output <out.heic> \
  --apple-photographic-styles --apple-style-data-producer identity-fallback \
  --debug-dir <debugdir>
```

`styles/style-metadata.bplist` 顶层结构（Python `plistlib` 可直接解析）：

| 键 | 类型 | 含义 |
|---|---|---|
| `1` | bytes, **51840** | styleData 主体（Float16 系数块；identity 版有已知 SHA256） |
| `7` | dict | 语义统计：PersonMasksValidHint / SkinRatio / PeopleRatio |
| `6` | dict | 逐通道色调映射统计（ToneMappedImage*SkinBased 等，含 p02~p98 分位、黑白点、highKey） |
| `i` | dict | Gain / OriginalRangeMin / OriginalRangeMax |
| `c` / `d` | bytes, 2048 | 待 R3 逐字段对照（GTC/查找表类） |
| `0`/`2`/`4`/`f`/`g`/`h`/`j`/`k` | 标量 | 版本/开关/系数位（含义待 R3 与上游 Swift 源对齐） |

debug 目录还产出 R3 需要的全部中间物：`semantics/*.l8`（Vision matte 平面）、
`native-photo-derived-scene-payload.json`（scene bundle）、
`linear-thumbnail.{png,hevc}`、`style-delta-neutral-tile.{png,hvcc}`、
`style-data-neutrino-readback.bin`（Neutrino 读回对照）。

## 6. R2 完成：Rust graft writer 全绿（2026-08-17）

`xdremux-conformance graft-styles <standard.heic> <styles-golden.heic> <out.heic>`
已实现并通过**上游 validate-apple 全套校验**（passed=true、isoGainMap=true、
semanticStyleProperties=true、styleDataLength=51840、donorContamination 干净；
ImageIO 单张 HDR 图 headroom=2.197692）。这证明：Rust 标准输出可完整承载
Styles 图，R3（SceneBundle 数学）与 R4（便携 matte）可以独立推进。

调试过程沉淀的两个关键事实（都已写入实现）：

1. **item id 与 grpl/altr group id 共享命名空间**：基座文件的 altr
   group_id（10078）与新增 delta tile id 撞车时，ImageIO 增益图图解析直接
   错乱（HDR 丢失 + 幻影第二张图）。fresh id 必须从
   max(item ids, group ids)+1 开始。
2. `isobmff::parse_iinf` 的 v2 类型启发式需包含 `uri `（styleMetadata 的
   infe 类型），否则 id 按 32 位误读。
3. golden 的 delta tiles 共享同一组属性（colr/hvcC/ispe）；逐 tile 复制会
   把 ipco 膨胀 20 倍，去重后 21 个属性足够。
4. mdat/idat 切片必须用 `BoxHeader::data_end`（64 位 size 头的 box 用
   `size-8` 会越界 panic）。

graft 目前从 golden 取 Styles 载荷（delta tiles 的 HEVC 字节、linear thumb、
bplist、sky matte）。R2 的边界就是这里：载荷生产（R3 场景数学 + R4 matte +
VT 编码）是下一阶段。

## 7. 附带发现：macOS 裸 CLI 的 constrained 路径崩溃（2026-08-17）

`golden_corpus.sh` 首轮运行：5/5 样本的 **constrained solver 转换全部在
learn-node 渲染阶段以未捕获 NSException 崩溃**（无输出文件）；identity
路径 5/5 稳定成功。

根因：`PLPhotoEditSource` 在当前 macOS 上是 3 参
`initWithURL:type:useEmbeddedPreview:`；兼容层（资源文本改写）只存在于
Flutter wrapper 的 `AppleFeatureResourceCompatibility`，上游裸 CLI 没有，
运行时编译出的 learn-node helper 仍调 4 参 selector -> 崩溃。iOS 进程内
版本（selector 自适应，见 ios-device-20260816.md）不受影响。

对 Rust 移植的含义：constrained 路径在 Apple 自己的平台上都要靠 wrapper
补丁才稳，进一步支持 Tier 1 以 identity 为锚点的策略；constrained 产物如
需 golden，走 iOS 设备或 Flutter wrapper 生成。

## 8. R1 收尾待办

- [x] 枚举 Portrait 7 个 mime item 的完整 content-type 清单：全部
      `application/rdf+xml`（2026-08-17 完成；`heif_graph_inventory-20260817.py`
      的 infe 解析仍有一字节偏移 bug，修正方式已验证：item_type 在
      body+8，name 在 body+12）
- [ ] 用 `debugDirectory` 跑 Swift 后端 dump styleMetadata bplist 内容
      schema（为 R3 SceneBundle golden 做准备）
- [ ] golden corpus 落位：样本为用户照片不进 git；沿 `tests/local_samples.rs`
      的 `XDREMUX_SAMPLE_DIR` 模式，写一个 `tools/golden_corpus.sh`：给定本地
      样本目录 -> 批量生成三类输出 + debug dump + conformance JSON，作为
      R2/R3 的对照基准


## 9. Photos 实际验收矩阵（2026-08-18，用户手动在 Mac Photos 测试）

| 文件 | 基座 | Photos 样式条 |
|---|---|---|
| golden（iOS Swift 完整产出） | iOS | ✅ |
| golden-rewrite（golden 经 Rust meta 重建） | iOS | ✅ |
| B: scaffold 基座 + golden 载荷 | macOS scaffold | ✅ |
| D: scaffold 基座 + identity 载荷 | macOS scaffold | ✅ |
| macOS std 基座 + graft | macOS 标准输出 | ❌ |
| Rust std 基座 + graft | Rust 标准输出 | ❌ |
| C: Swift CLI std 基座 + graft | Swift 标准输出 | ❌ |
| golden-wiring 变体 | Rust + 去 ISO auxC/auxl | ❌ |
| ftyp/Exif/MakerApple 变体 | 同上+元数据替换 | ❌ |

**结论**：
1. Rust graft 机制本身无损（golden-rewrite 通过）。
2. Photos 对 Styles 可编辑性的判定依据**不在 ISOBMFF 结构层**（B 与 C
   结构同构但行为相反），也不在主图编码（golden 主图是 bit-exact OPPO
   源，与失败基座一致）。剩余差异收窄到 **scaffold 阶段对文件做的
   ImageIO 全量重写**（scaffold 是 CGImageDestination 重编码产物，
   标准输出是 bit-exact 组装）。
3. 已排除的嫌疑：ftyp 品牌布局、Exif/MakerApple 标记、ISO auxC/auxl
   接线方式、sky matte 移植、item 结构（逐项验证通过）。
4. 工程结论：**Rust 全平台 Styles 输出需要自己的 scaffold 等价物**
   （ImageIO 兼容的基座重写），这正是 R3/R4 的内容。R2 图写入本身
   已闭合；在 Windows/Android 上产出 Photos 可编辑 Styles 文件
   需要 scaffold 阶段的跨平台实现或明确放弃（按研究文档的 Tier 划分，
   这是 Tier 1 的已知风险项）。


## 10. 最终验收矩阵补充（2026-08-18）

| 路径 | Photos 样式条 |
|---|---|
| iOS Swift 全管线 | ✅ |
| **macOS Swift 全管线（identity 起点）** | ✅（test-F） |
| golden-rewrite（Rust meta 重建） | ✅ |
| scaffold 基座 + graft（B/D） | ✅ |
| 标准基座 graft（Rust/macOS/Swift CLI） | ❌ |
| **纯 Rust 全链路（convert+scaffold+graft）** | ✅（R3b，2026-08-18） |
| **纯 Rust 全链路无 golden（convert+styles 原生载荷）** | ✅ 样式条 + **可调节**（R3c v2，2026-08-18） |

> R3c 可调节性备注：Photos 风格调节以 linear thumbnail 为重算基底，
> 黑帧占位会导致「有样式条但调不动」；真实缩略图（产品管线内从源像素
> 缩放生成，无需新解码器）即可恢复调节。零天空 matte 不挡调节，
> 仅影响天空分区精度（真分割 = R4）。

**最终结论**：
- 两个 Apple 平台的 Swift 后端 Styles 功能均完整可用（真机/真 Mac
  Photos 验收通过）。
- Rust graft 路径在 scaffold 基座上可用，在标准基座上不可用。
  scaffold 基座由 Swift Core 的 CGImageDestination 全量重写生成
  （含 ImageIO 重编码 + MakerApple 写入 + 语义 matte），这是
  Photos 开放样式编辑的门槛。
- 对 Rust 全平台化的含义：**Windows/Android 要产出 Photos 可编辑的
  Styles 文件，需要实现 scaffold 等价物**（基座 ImageIO 兼容重写 +
  语义 matte），这是 R3/R4 的必要工作面，而非可选优化。
- **2026-08-18 更新：R3b scaffold 等价物已实现并验收通过**。纯 Rust
  链路（convert → scaffold → graft-styles）产物在 Photos 出现样式条。
  scaffold 等价物无需像素重编码（主图码流本为 8-bit SDR 透传），
  工作面收敛为结构改写 + MakerNote 注入 + 零 matte 占位（真 matte
  由 R4 MediaPipe 补齐）。
- macOS 裸 CLI 的 constrained 路径在当前 macOS 27 上会因
  PLPhotoEditSource 4 参 selector 崩溃；Flutter wrapper 路径有兼容层，
  可正常跑 constrained 求解。
