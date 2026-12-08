# 参考标准

本目录存放项目实现所依据的国际标准中文译本。这些文件仅用于内部研究参考，版权归 ISO/IEC 所有。

## 相关标准清单

| 文件 | 标准 | 说明 |
|------|------|------|
| `ISO_IEC_23008-12_2025_zh.md` | ISO/IEC 23008-12:2025 | 高效图像文件格式 (HEIF)。规定 ISOBMFF 盒结构、图像项、派生图像（grid/iovl/tmap）、辅助图像、项属性、HEVC 封装等。是 Rust 端 `isobmff.rs` / `isobmff_write.rs` 的主要依据。 |
| `ISO_IEC_23008-12_2025_Amd_1_2025_zh.md` | ISO/IEC 23008-12:2025/Amd.1:2025 | HEIF 修改单 1。新增 `tmap` 色调映射派生图像项、`tmap` 品牌、约束范围网格 `cexg`、图像金字塔 `pymd`、区域划分组 `rgpa` 等。Rust 写入器生成 `tmap` + `dimg` 结构应据此对齐。 |
| `ISO_21496-1_2025_zh.md` | ISO 21496-1:2025 | 增益图元数据（动态范围转换）。规定增益图元数据 `GainMapMetadata` 结构、反归一化、重采样、增益图应用公式，以及 JPEG/HEIF 等容器中的存储方式。Rust 端 `gainmap.rs` 与 `edr.rs` 的核心依据。 |

## 关键章节索引

### ISO/IEC 23008-12（HEIF）
- §6.3 派生图像项的输出图像
- §6.5 项目属性（ispe / colr / pixi / auxC / hvcC 等）
- §6.6.2 派生图像项类型（`iden` / `iovl` / `grid`）
- 附录 B HEVC 图像文件格式（`hvc1` / `hvcC`）
- 附录 B.4 HEVC 特定品牌（`heic` / `heix`）

### ISO/IEC 23008-12 Amd.1
- §3.1.54 `tmap` 色调映射派生图像项定义
- §6.6.2.4 色调映射派生 + `ToneMapImage` 语法
- §10.2.6 `tmap` 品牌要求
- §6.5.41 约束范围网格 `cexg`

### ISO 21496-1
- §5 增益图元数据（`GainMapMetadata` / `GainMapChannel`）
- §6 增益图应用公式（反归一化、重采样、权重 W）
- 附录 C 存储增益图（二进制载荷、JPEG/HEIF 存储方式）
- 附录 B 颜色转换（增益图应用空间、基色转换）