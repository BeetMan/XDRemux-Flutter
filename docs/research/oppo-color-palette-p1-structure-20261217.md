# OPPO 调色盘 P1 第一阶段：`filter.info` 与私有尾结构整理和对照分析

> 日期：2026-12-17 晚。设备：PKJ110（X8 Ultra），ColorOS `17.0.2.300(CN01)`，相机 `7.006.430`，图库 `17.31.12`。
> 范围：只使用 P0 已拉取并确认替换完成的 **11 张最终成片**（9 张 Palette 生效 + 2 张普通基线）；快速 JPEG 中间副本不参与最终结构统计。全部为**真机实测**；凡从少量点推公式、字段名或固件内部原因之处明确标「工作假设 / 未验证」。
> 机读证据：`research-artifacts/palette-p0-20261217/{sample-summary.tsv,sample-summary.json,filter-info-layout.tsv,p1-control-contrasts.tsv,reports/*.json}`。样本总览见 `oppo-color-palette-p0-findings-20261217.md`。

## 0. 结论摘要

1. **Palette `filter.info` 的真实布局可以按 228 B 固定结构解析**：已用9张独立成片逐字节确认字段位置；只有代表实际变化的字段值不同，字符串区均 NUL 填充。版本全是 **5.1**，不是5.2。
2. **`filter.info` 不是「有调色盘界面就写入」**：11 张中9张有且 `isPalette=1, paletteAlgoUsed=1`；2张普通基线没有该条目。没有观测到 `isPalette=1 && paletteAlgoUsed=0` 的显式降级样本。
3. **`filterEnable` 不能当 Palette 总开关**：B1（标准、空 `filterType`）实际 Palette 生效但是 `filterEnable=0`；清透各张为1。是否实际调色要看 `isPalette` / `paletteAlgoUsed`，`filterEnable` 更像具名风格/第二段是否参与的指示。
4. **数值映射已有实证点**：影调0/100→0/100；强度52/100→52/100；饱和度UI −01/00/+100→`filterSaturation`0.99/1.0/2.0。`filterSaturation≈1+UI/100` 目前只是符合3点的**工作假设**，不能当完整公式。
5. **HEIC 正样本的私有尾是稳定6条**：`private.emptyspace → hdr.transform.data → src.image → filter.info → local.uhdr.gainmap.data → local.uhdr.gainmap.info`，payload 连续无洞，接紧凑 JSON manifest，再接 `NUL+"jxrs"+u32(JSON长度+9)`。manifest 按条目名字典序，不是 payload 物理顺序。
6. **普通基线仍有私有 UHDR 尾**：A1×2 有 `hdr.transform`、`local.uhdr.gainmap.data/info`、`private.emptyspace` 共4条，但没有 `filter.info` 和 `src.image`。所以「没有 Palette 尾」不等于「没有私有 HDR 尾」。
7. **载体影响尾类**：Live Photo 开的最终 JPEG Ultra HDR 也含同结构 `filter.info` Palette 状态，但尾成员变为 JPEG/Live Photo 那套，不含 HEIC 的 `src.image`、`local.uhdr.gainmap.*`。只按 HEIC 6条模型解析所有 Palette 成片会漏平台变体。
8. 仍未实测：version 5.2、`portraitMaskUsed=1`、明文/加密人像遮罩、非零柔光、其他具名风格、`paletteAlgoUsed=0`。§1–7只做元数据/结构整理，没有做像素级复刻；随后新增的 Gallery 再编辑真机实验与非人像输出见 §8.3。

## 1. `filter.info` 的固定布局（9张正样本实测）

小端序。偏移相对 `filter.info` payload 起点；长度均为 **228 B**。下表中的字段名沿用之前 Gallery 逆向命名；B1等新样本已经使部分名字的语义需要重新表述。

| 偏移 | 字节 | 类型/编码 | 字段 | 9张中观察到的值 | 备注 |
|---:|---:|---|---|---|---|
| 0 | 4 | f32 LE | `version` | 5.1（原始 `33 33 a3 40`） | 9/9；无5.2样本 |
| 4 | 4 | i32 LE | `filterIntensity` | 100、52 | 与UI风格强度逐值相同（2点） |
| 8 | 4 | i32 LE | `srcOrientation` | 90 | 本轮未变；9张皆90 |
| 12 | 4 | i32 LE | `srcMirror` | 0 | 本轮未变 |
| 16 | 4 | i32 LE | `softLightEnable`（旧命名） | 0 | 仅“无柔光”，未验证非零 |
| 20 | 4 | i32 LE | `softLightType`（旧命名） | 0 | 同上 |
| 24 | 4 | i32 LE | `filterEnable` | 1（清透样本）；0（B1标准tone100） | 与具名风格/空类型强相关，不外推硬件含义 |
| 28 | 100 | UTF-8，NUL填充 | `filterType` | `qing_tou.bin`；空字符串 | 所有观测中余下填充字节为0；空不是 `"default"` |
| 128 | 4 | f32 LE | `colorTemperature` | 4555.0、4572.0、4595.0 | 场景曝光变化；不是用户Palette滑块 |
| 132 | 4 | f32 LE | `luxIndex` | 正常光约394.7–396.2；pilot 512.75 | 场景统计，不应当作受控输入；单位/真实性不做推断 |
| 136 | 4 | f32 LE | `filterSaturation` | 0.99000001、1.0、2.0 | 对应UI −01、00、+100；见§3 |
| 140 | 4 | i32 LE | `isPalette` | 1 | 9/9 Palette正样本都是1 |
| 144 | 4 | i32 LE | `paletteAlgoUsed` | 1 | 9/9；未取到0样本 |
| 148 | 4 | i32 LE | `portraitMaskUsed` | 0 | 9/9；与无mask条一致 |
| 152 | 4 | i32 LE | `filterTone` | 0、100 | 与UI影调逐值相同 |
| 156 | 50 | UTF-8，NUL填充 | `captureMode` | `"common"` | 余下填充0；其他模式未测 |
| 206 | 10 | 未定义/全0 | — | 9/9全0 | 没有信息分配字段；不要解释为固定结构之外的隐含数据 |
| 216 | 4 | f32（旧读法） | avgLuma位置 | 9/9均0.0 | 旧 Find X10 5.1样张此区非零；本构建是否写入/忘写未知 |
| 220 | 4 | f32（旧读法） | brightLuma位置 | 9/9均0.0 | 同上 |
| 224 | 4 | f32（旧读法） | darkLuma位置 | 9/9均0.0 | 同上 |

### 1.1 差分旁证

- 9张逐字节比较，**发生变化的字节仅位于**：offset 4；24；28–39（`qing_tou.bin` 字符区）；129–130（色温float因值改变）；132–139（lux float）；152（tone低字节）。其他字节并非全都“保留”：例如 `isPalette=1`、`filterSaturation=1.0` 的高字节同样恒定；仅说明本轮对照未改变它们。
- 常量字符串尾部、`captureMode` 尾部以及206–227全部为0；旧样张的亮度统计在本轮9张未出现，不应把旧研究中的非零值当成当前新样本已确认。
- **没有发现额外的 Palette-5.2 字段**：5.1时已用满228 B固定布局；若5.2只有版本门改变mask载体（新版图库代码），不要求新增结构成员。新固件是否只在Portrait路径写5.2，仍待人像样本。

机器可读布局：`filter-info-layout.tsv`。

## 2. 触发出什么结构与值

### 2.1 观察矩阵

| 情形 | 样本 | `filter.info` | `filterEnable` | `filterType` | `paletteAlgoUsed` |
|---|---|---|---|---|---:|
| 普通照片、无 Palette/滤镜 | A1-baseline、A1-repeat | 无 | — | — | — |
| 标准·原生质感、影调100（纯基础阶段） | B1 | 有 v5.1 | **0** | **空字符串** | 1 |
| 清透·原生质感、tone0/sat0/int100/柔光无 | A2正常光×3、B5重置 | 有 v5.1 | 1 | `qing_tou.bin` | 1 |
| 清透 + tone100，饱和度−01或+100，强度100/52 | B2、B3、B4 | 有 v5.1 | 1 | `qing_tou.bin` | 1 |
| 清透中性但 Live Photo 开 | A2-liveon-final（最终JPEG） | 有 v5.1，字段同A2系列 | 1 | `qing_tou.bin` | 1 |

- **已实测判据**：要判断调色盘是否实际生效，优先 `filter.info` 存在且 `isPalette=1 && paletteAlgoUsed=1`。不要只检查 `filterEnable` 或 `filterType` 非空（B1反例）；也不要仅凭界面在当前Tab。
- **工作假设**：`filterEnable` 可能对应“具名滤镜阶段启用”；标准tone100仍由 Pal./基础自适应管，filterEnable0；清透风格启用为1。需换更多风格/强度0/关闭风格等验证。
- `paletteAlgoUsed` 在样本里只见过1；静态原生日志提到的骨架 `isPalette=1,paletteAlgoUsed=0` 未取得真实文件，不把推测的降级文件当已实测。
- 普通基线（A1）与标准中性结果都无 `filter.info`；用户明确后者就是A1，不再设 B0。故目前无法从文件区分“标准全中性时内部是否跑恒等计算”，只能说落盘是普通基线类。

### 2.2 用户参数到落盘值

| 输入 | 实测对 | 结论标签 |
|---|---|---|
| UI 风格强度 100 / 52 | file `filterIntensity` 100 / 52 | 已实测逐值；中间全段线性未测 |
| UI 影调 0 / 100 | file `filterTone` 0 / 100 | 已实测两端整数；负值/中间未测 |
| UI 饱和度 −01 / 00 / +100 | file `filterSaturation` 0.99 / 1.0 / 2.0 | 已实测3点；`1+UI/100`为工作假设；注意+100写2.0而非上限1 |
| 清透 → `qing_tou.bin`；标准 → 空 | `filterType` | 已实测映射；其他风格未测 |
| 重置 | tone0、sat1.0、intensity100、仍qing_tou/filterEnable1 | 已实测；本次重置保留清透风格；不保证其他状态是否保留 |

## 3. 尾部结构整理

### 3.1 HEIC Palette 正样本：8张同构

8张：A2-pilot、A2-liveoff-final、A2-2110-latest、B1、B2、B3、B4、B5。全部真HEIC，`jxrs`。

**payload物理顺序（自低地址到高地址）连续无间隙：**

```
private.emptyspace (4B)
hdr.transform.data (4300B)
src.image (JPEG SOI, ...)
filter.info (228B)
local.uhdr.gainmap.data (JPEG SOI, ...)
local.uhdr.gainmap.info (80B)
[紧接着就是] manifest JSON [{"length":...,"name":"...","offset":...,"version":1},...]
NUL + "jxrs" + little-endian u32 (JSON字节数 + 9)
EOF
```

- 实测8/8：按物理起点排序的 payload 与前一个 end 恰好相接，gap=0；最后一个entry end = JSON start；总尾从 `private.emptyspace` 起点（即payload起点）到EOF。
- manifest对象键顺序 `length,name,offset,version`，条目**按name字典序**（不是物理顺序）；`offset = json_start - payload_start`，回推定位。8张 HEIC正样本 JSON 长 **425 B**，footer u32=**434**，恰为425+9；尾最后9字节 `00 6a 78 72 73 b2 01 00 00`（具体u32小端随固定结构为434=0x1B2）。
- `private.emptyspace`是第一个4B payload，也是总长度类管理项（具体语义由现有Rust注释/结构对照，不在本轮重新证明），其值随总尾大小变化。
- `filter.info`后紧邻的是gainmap JPEG数据；gainmap.info位于JSON前，其最后若干字节可能为0；不能凭JSON前有0就断言对齐padding。
- 所有HEIC正样本共同的前置顶层盒：`ftyp@0+24`、`meta@24+3126`、`free@3150+345`、`mdat@3495+变长`、随后 `QTI @变长+约65–71KB`，然后私有payload区。各张mdat/QTI大小随内容变化，固定区偏移一致。本轮未对meta内容做新解析，不断言其中有无任何item；能确认的是私有尾承载有效Palette状态并主导本机识别路径。

### 3.2 普通基线 HEIC：2张同构

物理payload顺序：

```
private.emptyspace (4B) → hdr.transform.data (4300B) → local.uhdr.gainmap.data → local.uhdr.gainmap.info (80B) → JSON → NUL+jxrs+u32
```

- manifest JSON长292 B，u32=301=292+9；4条payload连续无gap。
- 与Palette HEIC正样本相比，**缺 `src.image` 和 `filter.info` 两条**；仍保留私有UHDR核心3项+长度项。`hdr.transform.data`长度4300与正样本相同。
- 两张A1各自原片大小723,614 / 717,769 B不同、gainmap长度232,017 / 230,270 B不同；说明同设置重拍压缩大小非恒定，文件大小差不能直接当效果强度。

### 3.3 Live Photo 开最终JPEG：不同载体的同字段

最终 `liveon-final_…jpg` 是标准 Ultra HDR JPEG（userId；实际11,082,006 B），不是HEIC。`jxrs` manifest JSON长466 B，u32=475=466+9；7条按名字典序。物理payload顺序：

```
private.emptyspace → hdr.transform.data → capture.mode → filter.info → fb.param → live.subVideoSize → live.subVideo → JSON → NUL+jxrs+u32
```

- `filter.info`仍228 B、v5.1、同字段值；说明该状态记录结构可跨HEIC/JPEG最终载体出现。
- 但 HEIC那套 `local.uhdr.gainmap.data/info` 与 `src.image` **不在**最终JPEG Palette尾；Live Photo特有视频/尺寸等附加payload在此。因此 `src.image`/gainmap对只是“Palette HEIC正样本”规律，不能写成“所有Palette成片必有”。
- 历史快速JPEG（`quick-liveon`/`quick-liveoff`副本）只有 `private.emptyspace`4B条目，是待替换中间态，不要把它归入最终结构统计。

## 4. 对照分析：哪一对到底控制了哪些变量

细节表：`p1-control-contrasts.tsv`。

| 对照 | 匹配/固定 | 实际改变（元数据实测） | 能说明什么/局限 |
|---|---|---|---|
| A1基线×2 | 同样普通无Palette路径、正常室内光同场景 | 仅拍摄瞬间/gainmap压缩大小微差；结构4条一致 | 普通基线可重复；无filter.info不是偶然 |
| A2-2110-latest vs B5（自动重置） | 均清透、tone0、sat1.0、int100、柔光关、temp4555 | lux差别仅395.269→394.792（+0.477），filter.info核心字段完全一致 | 最强重复性对照；重置能回到A2中性状态并仍写Palette；证明实测不是一次性异常 |
| A2-2110-latest vs B2 | 清透、int100、无柔光、正常室内光 | tone0→100；饱和度UI00→−01，即1.0→0.99；temp4555→4572（+17）；lux395.269→395.397（+0.128） | 近似“影调+100”主效应；小饱和度差+场景统计差需带入模型，不是严格同值单变量 |
| B2 vs B3 | 清透、tone100、int100、无柔光、temp4572 | 只改饱和度UI−01→+100，file0.99→2.0；lux394.789 vs395.397（差0.608，自然抖动） | 最强的正向饱和度对照，用于分析色调/饱和度变换输出响应 |
| B3 vs B4 | 清透、tone100、sat2.0、无柔光、temp4572 | 只改风格强度100→52；file intensity100→52；lux差0.009 | 最干净的风格强度对照；其余 filter.info 字段无变化 |
| B1 vs B2 | tone100、sat1.0、int100、无柔光、正常光 | filterEnable0→1；filterType空→qing_tou.bin；temp4555→4572；lux差0.692 | 可以研究“具名qing_tou风格阶段”是否改变像素/增益关系；场景统计略差，不是完美严格 |
| B1 vs B5 | 都是Palette正样本，标准 vs清透；B1 tone100温度4555 lux394.705；B5 tone0温度4555 lux394.792 | tone100→0、filterEnable0→1、type空→qing_tou、sat同为1.0/int100 | 同时变两变量，不能当影调单变量；可用于产品风格默认比较 |
| A1 vs Palette HEIC正样本 | 同正常室内光同场景、相近时间 | 除像素/编码不同，云私尾由4条增加到6条（增加filter.info+src.image）；普通基线的UHDR项都保留 | 结构/路径对照。像素、压缩大小受多设置影响，不是算法归因 |
| Liveon最终JPEG vs HEIC正样本 | 同Palette状态；载体LivePhoto开/关 | filter.info字段同；尾类型/条目集合改变，JPEG无src.image/gainmap对 | 解析必须按容器分流；字段层可共用schema |

### 4.1 当前最可信的四条对照主线

1. **重复性**：A2 latest↔B5，应先用它验证解析/测量噪声。
2. **影调**：A2 latest→B2（近似+100，小饱和度扰动明确记录）；若要更严格可在同一清透状态再拍tone负值/中间，但不阻塞结构分析。
3. **饱和度**：B2→B3（0.99→2.0，tone100固定）。
4. **第二段风格强度**：B3→B4（100→52，tone/sat固定）；B1可辅助看无具名风格时基础阶段。

## 5. 哪些已有结论可升级、哪些仍不能

### 5.1 可写入实现/解析器的不变量（在当前固件本轮样本范围）

- Palette `filter.info` 可先按228B小端布局解析；版本读f32并阈值判断，勿直接等值比较float。
- `filterType`/`captureMode` 应读到第一个NUL并验证填充，不要假定总长恰好字符串长度。
- 查找与重建尾时按manifest的name/offset/length，不按JSON顺序推断payload物理顺序；payload实际连续且可原样重建。
- 识别Palette正样本用 `isPalette==1 && paletteAlgoUsed==1`；非Palette基线是无该entry而非0。
- `filterInfo`之外仍有原生私有UHDR条目，任何清理策略只针对Palette字段时不要误删gainmap/transform。
- 对Live Photo JPEG与HEIC分别建模；`src.image`/gainmap尾只对HEIC成立（至少在本轮9张正样本中8张HEIC有，1张JPEG没有）。

### 5.2 工作假设/待验证

- `filterSaturation=1+UI/100`是否覆盖负值、强度0、上下限；目前仅拟合3点。`filterTone`是否就是UI整数全部范围未知。
- `softLightEnable/Type`非零编码、是否允许4档还是7/10tick中间值；没有样本。
- `filterEnable` 精确命名/语义、与空filterType、强度0是否互动；只有相关性实测。
- `paletteAlgoUsed=0`真实降级时文件是否仍写filter.info、version是否仍5.1；无样本。
- version5.2及crypt条目是否只在人像 mask 使用条件出现；仍只由图库静态消费者支持。
- 亮度三统计为何在本机型所有正样本为0；不从零值推断实际场景亮度或算法不使用它（旧样张及内部代码曾出现非零）。
- 本轮没有 Gallery 重编辑后另存对照，不能声称已经实测“修改调色盘后filter.info如何改/mask如何保留”；那是P1下一子项。

## 6. 建议的P1下一步（不需先大量盲拍）

1. **落一个只读解析/校验原型**：按§1字段表读取228 B、检查NUL padding/枚举/浮点范围，输出结构化JSON；用11张最终样本做正反测试；不要先把某单一公式写死成强校验拒绝未知合法版本。
2. **做像素/压缩层面的初步量化**：先锁定B3 vs B4（仅强度）及A2 latest vs B5（重复性噪声），比较主图解码亮度/色度、gainmap大小/均值、src.image尺寸；以重复噪声作基线。仍属于P1观察，不宣称复刻算法。
3. **下一条真机数据优先真人Portrait**以验证5.2/crypt；柔光次之。继续拍可选负饱和度/其他风格补覆盖，不要求精确小数值。
4. 产品侧仍不因P1结构成功就自动进入P4；G2需要判断XDRemux仅保留/展示配方还是确实要复现像素效果。

## 7. 复现命令

```bash
ART=/Volumes/MacData/XDRemux/research-artifacts/palette-p0-20261217
python3 "$ART/tools/inspect_palette.py" "$ART/originals/A2pilot-adjusted_IMG20261217205129.heic"
python3 "$ART/tools/inspect_palette.py" "$ART/originals/B1-tone100_IMG20261217211511.heic" --json
# 总表、字段布局、对照表：
column -ts $'\t' "$ART/sample-summary.tsv" | less -S
column -ts $'\t' "$ART/filter-info-layout.tsv" | less -S
column -ts $'\t' "$ART/p1-control-contrasts.tsv" | less -S
```

本次整理只读原始证据，未改手机相机设置/照片；`inspect_palette.py`只读解析，JPEG最终样本不再误走ISOBMFF top-box检查。

## 8. 已落地工具（`tools/research/oppo_palette.py`）

只读 CLI + 自包含测试已加入仓库；不调用写接口、不改原片。

### 8.1 命令

```bash
cd XDRemux-Flutter
python3 tools/research/oppo_palette.py inspect  /path/final.heic
python3 tools/research/oppo_palette.py inspect  /path/final.heic --json
python3 tools/research/oppo_palette.py validate /path/final.heic [--json] [--strict]
python3 tools/research/oppo_palette.py diff     /path/a.heic /path/b.heic [--json]
python3 tools/research/oppo_palette.py pixel-stats   /path/final.heic [--max-dim 256] [--json]
python3 tools/research/oppo_palette.py pixel-compare /path/a.heic /path/b.heic [--max-dim 256] [--json]
python3 -m unittest discover -v -s tools/research -p test_oppo_palette.py
```

- `inspect`：按真实字节格式分JPEG/HEIC，解析 `jxrs/jxrsq/wtmk` footer、manifest、每条 payload位置/长度/哈希、`filter.info`228B字段；给出 `palette_active`、`heic_baseline_no_palette_metadata`、`likely_quick_jpeg_intermediate` 等分类。
- `validate`：结构错误才使退出码1；未知版本/额外尾名/未实测组合给 warning，不因“没在P0出现”直接判无效。`--strict` 时任何 warning也算失败。检查 footer长度、JSON、重名、payload越界/连续、字段有限性/范围、UTF8/NUL填充、JPEG SOI，以及根据静态Gallery规则在v5.2+maskUsed1期待crypt（v5.0–5.1期待明文）；maskUsed0却出现mask给orphan警告。HEIC profile仅报告当前固件观察偏差，不冒充标准拒绝规则。
- `diff`：逐字段比较文件实际元数据、版本、容器类型、尾条目增删及payload长度变化；用于B2/B3、B3/B4这类对照自动化。
- `pixel-stats` / `pixel-compare`：可选macOS后端 `sips`（ImageIO）把主图解为低分辨率未压缩BMP，纯stdlib读BMP并计算显示参考sRGB编码亮度BT.709、RGB均值/标准差、均值(max−min)色度/HSV饱和度、暗/亮比例；两图给出有符号均值差、绝对均值差、RMS亮度差、分位数及>2通道差像素比例。**这是显示预览的探索性差异，不是线性光色度ΔE、原始HEVC/gainmap像素或HDR重建，也不能当原厂调色公式**；非macOS未实现其他解码后端，清晰报错。

### 8.2 实测冒烟

- 自包含单测 **22 passed**（合成合法/损坏尾、5.1/5.2 mask门、baseline、quick JPEG错扩展名、JPEG Palette、wtmk Gallery编辑输出、差分、BMP解码与差统计）。
- 11张最终原片 `validate --strict` **11/11 strict_valid true，0 error 0 warning**；其中 `palette_active`9、`heic_baseline_no_palette_metadata`2。历史快速中间副本触发扩展名不符/快速中间态警告（不冒充最终）。
- `pixel-compare` 真实解码冒烟输出存 `research-artifacts/palette-p0-20261217/pixel-precompare-smoke.tsv`。例：重复对 A2 latest→B5 的均值RGB绝对差2.372/255、均值|ΔY|2.164；B3→B4（只改强度100→52）分别为5.760、5.491；B2→B3（饱和0.99→2.0）为3.736、3.247，均值HSV饱和度0.156→0.170。A2 latest→B2 影调近似对照 ΔY均值+19.418。以上只用未证明解码后端冒烟/样本噪声参照，不在此下“算法已复刻”或显著性结论。
- 工具不会自动等待设备离屏落盘；`likely_quick_jpeg_intermediate`只是快速JPEG4B占位经验规则，不保证识别所有中间格式，正式分析仍须确认真HEIC最终文件。

文件：`tools/research/oppo_palette.py`、`tools/research/test_oppo_palette.py`；对应 ignored-research 例外加入 `.gitignore`。

### 8.3 真机 Gallery 再编辑后的扩展（2026-12-17 22:10–22:21）

用户授权 ADB 操作后，已对 B4 副本完成图库“风格→清透→调色盘再编辑→风格强度52拖到97→完成→保存→存为新图”。首次实测到 Gallery 输出不是HEIC而是标准Ultra HDR JPEG，并使用 **`wtmk` footer**（`NUL+"wtmk"+u32(JSON+9)`），尾含 `edit.project.config/entity/save_option` 等8条；其中 `filter.info` 与源B4逐字节相同（intensity仍52），新强度存在 `edit.project.config.arguments["qing_tou.bin"]=0.97`。工具已扩展 `wtmk`与`gallery_edit`解析；产品Rust解析尚未改。22:38解锁后重开已验证 UI恢复97（取 edit.project.config 而非基线 filter.info52）；再把强度拖到55另存得第二份JPEG (`2fd886fa…`)，filter.info仍逐字节不变52而 config更新为0.55，重开显示55，像素预览随强度降低回到接近B4基线。完整证据与二次保存结果见 `docs/validation/oppo-gallery-palette-reedit-20261217.md`。
