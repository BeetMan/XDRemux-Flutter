# 研究 03：HarmonyOS 原生 `MovingPhoto` 写入规范与图库实测

> **建议分支**：`research/harmony-moving-photo`
> **建议 Worktree**：`git worktree add ../wt-harmony-moving -b research/harmony-moving-photo dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`（HarmonyOS 7 / API 26）
> **前置**：不依赖任务 B 鸿蒙主 UI 改造，可完全并行；修改任何 `.ets` 前须加载 `hmos-arkui-develop-skill`

---

## 1. 问题与目标

目前鸿蒙原生版（[apps/harmony/](../../../apps/harmony/)）处理动态照片的路径主要是：
- Android/OPPO Motion Photo → 合成 Apple Live Photo（导出 `.pvt.zip` 给苹果设备）；
- 即将同步的任务 B：Apple 实况 → Google Motion Photo（`google-heic` / `google-jpeg`）或保留 `.pvt.zip`。

但对**鸿蒙用户本机留存**而言，最自然的终点是把 Apple 实况（`HEIC + MOV`）或 OPPO 动态照片直接写进**华为系统图库作为原生可播放、可点亮 HDR 的华为动态照片（MovingPhoto）**。

**研究目标**：验证 HarmonyOS 7（API 26）`PhotoAccessHelper` 的原生 `MovingPhoto` 写入接口、视频编码/容器限制（MOV vs MP4、HEVC vs H.264、封面时间戳）及写入后的 HDR 点亮表现。

## 2. 已有基础与证据

- 鸿蒙端已有 `PhotoAccessHelper` 基础接入（[Index.ets](../../../apps/harmony/entry/src/main/ets/pages/Index.ets#L23)）、`LivePhotoBundleZip.ts`、`TransferInbox.ts`。
- 华为实况与 XMAGE 格式参考：[huawei-xmage-format.md](../huawei-xmage-format.md)、[harmonyos-support.md](../harmonyos-support.md)。
- 已知约束：HarmonyOS 7 沙箱与相册写入强依赖安全控件（`SaveButton`）或 `MediaAssetChangeRequest` 授权链路，需实测 `PhotoSubtype.MOVING_PHOTO` 是否支持安全控件无感保存，还是必须申请 `WRITE_IMAGEVIDEO` 权限。

## 3. 分步研究计划

### Step 1：API 26 SDK 头文件与文档调研
1. 使用 `devecocli` 文档工具查询 `@kit.MediaLibraryKit` 中 `photoAccessHelper.MediaAssetChangeRequest.createAssetRequest`、`PhotoSubtype.MOVING_PHOTO`、`ResourceType.IMAGE_RESOURCE` + `ResourceType.VIDEO_RESOURCE` 的最新 API 26 签名与权限要求。
2. 明确以下约束：
   - `IMAGE_RESOURCE` 是否支持带 ISO 21496-1 `tmap` 的 `.heic` 与双层 HDR `.jpg`？
   - `VIDEO_RESOURCE` 是否接受 Apple 实况原始 `.mov`（QuickTime），还是强制要求 `.mp4`（ISOBMFF）？是否要求保留/重写封面时间元数据？
   - `SaveButton` 安全控件（`showAssetsCreationDialog` / `createAssetsWithShortTermPermission`）是否支持 `MOVING_PHOTO` 双资源创建？

### Step 2：抓取一台鸿蒙真机实拍动态照片做格式对照
- 从 Pura X（HarmonyOS 7）导出 1 张原机拍摄的 HDR 动态照片，用 `exiftool` / `ffprobe` / Rust `motion_photo` 探针分析其图库落盘结构（静帧容器、视频容器与编码、封面时间元数据、HDR 增益映射是否完整保留）。

### Step 3：最小隔离写入实验（仅在研究分支）
1. 在 `research/harmony-moving-photo` 上做一个独立实验入口（不改动正式设置页主流程），依次实测 4 组写入：
   - 组 1：Apple 实况原始 `IMG_3715.HEIC` + 原始 `IMG_3715.mov` 直接写入 `MOVING_PHOTO`；
   - 组 2：Apple 实况 `IMG_3715.HEIC` + 无损重封装为 `.mp4` 的视频流写入 `MOVING_PHOTO`；
   - 组 3：OPPO ProXDR 转换后的 ISO HDR HEIC + 提取的视频流写入 `MOVING_PHOTO`；
   - 组 4：双层 ISO HDR JPEG + 视频流写入 `MOVING_PHOTO`。
2. 在真机华为系统图库中逐项验收：是否识别为动态照片角标、长按是否流畅播放（含声音）、HDR 是否点亮、封面帧是否对准原实况封面、编辑/分享是否异常。

## 4. Go / No-Go 退出标准

- **Go**：至少一组（理想为组 1 或组 2 无损重封装 MP4，无需重编码视频）能在华为系统图库中同时满足：**① 正常识别并播放动态照片；② HDR 正常点亮；③ 无需高危受限权限（可用系统安全控件/标准保存流程）**。达成后输出设计稿，作为鸿蒙原生版新增导出模式「存为鸿蒙动态照片」。
- **No-Go / 暂缓**：若 `MOVING_PHOTO` 写入强依赖系统级受限权限（普通签名无法上架/安装）或强制抹除 HDR 增益映射，则明确记录边界并继续以 Google Motion Photo + `.pvt.zip` 为主。

## 5. 分支与交付物

- 实验代码仅留在 `research/harmony-moving-photo`（注意不混入 `wt-harmony-native` 的 `hevc_probe` WIP）。
- 交付 `docs/research/harmony-moving-photo-YYYYMMDD.md`（API 26 权限矩阵、原机样本结构分析、4 组真机实测结果与结论）。
