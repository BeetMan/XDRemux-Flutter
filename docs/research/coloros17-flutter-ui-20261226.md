# ColorOS 17 风格控件调研与 Flutter 落地路线（2026-12-26）

参考项目：[`21Z121Z1/OPPO-RAW-MAX-Patch`](https://github.com/21Z121Z1/OPPO-RAW-MAX-Patch/releases/tag/v1.0)（应用名 **集团影像能力**，`com.imaging.capability` v1.0.0）
对应原型：[`experiments/coloros_ui_demo/`](../../experiments/coloros_ui_demo/)

---

## 1. 参考 App 架构拆解与取舍

该 App 采用「三层混合 + 优雅降级」方案还原 ColorOS 17 / COUI 17：

1. **运行时跨包借用真机原生 COUI 控件（`CouiBridge.kt`）**
   - 通过 `createPackageContext("com.coloros.gallery3d", CONTEXT_INCLUDE_CODE | CONTEXT_IGNORE_SECURITY)`（备选 `com.oplus.gallery`）加载系统相册 ClassLoader 与资源，直接实例化 `COUIButton` / `COUISwitch` / `COUIChip` / `COUICardView` / `COUIAlertDialogBuilder` / `COUIBottomFloatingAccessoryNavigationBar`。
   - **评估**：不适合 XDRemux。强绑定单一厂商系统相册类名/字段，且大量混用 `AndroidView` 会带来纹理合成开销与模糊层隔离问题；XDRemux 为跨平台（Android / iOS / macOS / Windows / Linux + OHOS）应用，应坚持纯自绘方案。
2. **调用 Oplus 框架材质接口（`ColorOSMaterial.kt` / `ProgressiveEdgeBlur.kt`）**
   - 反射调用 `OplusViewBackgroundRenderEffect`、`OplusRenderEffect.createGradientBlurEffect`、`OplusMaterialUtil` 实现仅模糊背景、边缘三次曲线渐进模糊和 G2 圆角。
   - **评估**：部分能力在 Flutter 上可通过 `BackdropGroup` + `BackdropFilter.grouped` + `ui.ImageFilter.shader` 跨平台替代，无需绑定厂商 API。
3. **自研 AGSL 着色器与解析物理引擎（最值得借鉴）**
   - 作者主动清掉原生 COUI 阴影/轮廓光，改用自研着色器消除色带与硬跳变：
     - **双层混合毛玻璃**（`Overlay` / `ColorDodge` + `Luminosity` + `±0.005` 空间抖动）
     - **凝光倒角边**（`pow(sdf, 4.0) * 0.8 + 0.2 * sdf` 外锐内柔折射衰减 + 对称曼哈顿周长双极照明）
     - **顶部受光高斯 SDF 投影**（浅色 6.2% 黑影 / 深色 OLED 8.2% 纯白焦散微光 + 内部镂空）
     - **G2 连续超椭圆 / 平滑跑道轮廓**与**严格同心圆角**（外圆角 = 内圆角 + 边距）
     - **6 轴闭合解析解弹簧**、**2D 橡皮筋 + 面积守恒拉伸挤压（$s_x \cdot s_y = 1$）**、**Duffing 立方硬化多选涟漪**
     - **排版细节**：行内比例数字（`-0.011em`）vs `tnum` 等宽计数器、中英混排加空格与数字-单位不换行空格 `\u00A0`、大标题视觉墨水底边对齐（`visualBaselineSlot`）。
4. **私有系统桥接（不照搬）**
   - `HiddenApiBypass` + `ViewSeamlessRemoteTransition` 与修改 `WindowManager.LayoutParams.privateFlags` 易受 ROM 升级和商店审核影响；公开 API 路线（`Notification.ProgressStyle` + `setShortCriticalText` + `android.requestPromotedOngoing`）可按需在 Android 端独立引入。

---

## 2. Flutter 3.50+ 技术映射

| 模块 | Flutter 3.50+ 实现 | 跨平台 / 后端兼容性 |
| --- | --- | --- |
| G2 超椭圆与平滑跑道轮廓 | 纯 Dart `buildSmoothRoundRectPath`、`SmoothRoundedBorder`、`SmoothRoundedClipper` | 全平台一致，与 GLSL SDF 误差 `<= 0.03 px`，兼容 OHOS 旧分支 |
| 双层混合毛玻璃 | Impeller：`BackdropGroup` + `BackdropFilter.grouped` + `ui.ImageFilter.compose(shader, blur)`；Skia：通过 `ui.ImageFilter.isShaderFilterSupported` 自动回退 `blur` + 双层半透明遮罩 | 渐进增强 |
| 凝光倒角边 / SDF 投影 / 融球液桥 | 独立 GLSL 460 片元着色器（`shaders/*.frag`），不采样背景纹理，单次 `drawRect` 绘制 | Impeller / Skia 通用，单次绘制 `< 0.15 ms` |
| 渐进边缘模糊 | 窄带 `BackdropFilter` + 渐变遮罩，或 Impeller `ImageFilter.shader` | 按低端机帧时间可选降级 |
| 弹性形变与一镜到底变形 | 纯 Dart `AnalyticSpringAxis` / `CouiTouchMotionPhysics` / `DuffingCellController` + `Ticker` + `ValueNotifier`（零 `setState`） | 120–144 Hz 零重组，双向可打断 |
| 排版纪律 | `ThemeExtension<ColorOsTokens>` + `FontFeature.tabularFigures()` + `formatMixedText` + `VisualBaselineTitle` | 纯 Dart 立即可用；Android 可选通过 `MethodChannel` 联动 ColorOS `font_variation_settings` |
| 触感 / 流体云 | Android `MethodChannel` 调用公开 `ProgressStyle`（API 36+，ColorOS 17 需 `setColorized(false)`）与节流触感 | 零私有 API |

---

## 3. 落地注意事项与避坑点

1. **AGSL → Flutter GLSL 460 差异**：使用 `FlutterFragCoord().xy` 与预乘 Alpha 输出；`ui.ImageFilter.shader` 的首个 uniform 必须是引擎填充的 `vec2 uSize`，且需在 `#ifdef IMPELLER_TARGET_OPENGLES` 下翻转 `uv.y`。
2. **Windows 着色器编译兼容性**：`flutter test` / `impellerc` 会警告含 `sampler2D` 且在 `main()` 中有多处 `return;` 的片元着色器可能导致 Windows 编译错误（`coui_glass.frag` 已改为单出口 `if/else` 结构消除警告）。
3. **控制 `BackdropFilter` 离屏拷贝次数**：悬浮底栏的左/中/右多个胶囊必须放入同一个 `BackdropGroup` 并使用 `BackdropFilter.grouped`。
4. **OHOS Flutter 分支滞后风险**：涉及 `BackdropGroup`、`ImageFilter.shader`、`ClipRSuperellipse` 等较新 API 应封装在独立适配层中并保留降级路径。
5. **桌面端交互差异**：鼠标指针下应克制拖拽形变幅度（Demo 中鼠标 `maxStretch=7dp`、`maxScale=1.045`），触摸指针下保持完整果冻弹性。

---

## 4. 远期分阶段规划（P0–P3）

- **P0：设计语言与排版底座（纯 Dart，零风险）**
  - 在 `apps/flutter/lib/ui/theme/` 与 `primitives/` 沉淀 `ColorOsTokens`、语义字阶、`formatMixedText`、G2 `SmoothRoundedBorder`、分组卡片和同心圆角弹窗，逐步从 `main.dart` 剥离视觉组件。
- **P1：GPU 材质层（GLSL 着色器 + 自适应毛玻璃）**
  - 接入 `sdf_shadow.frag`、`bevel_rim.frag`、`coui_glass.frag` 与 `BackdropGroup` 悬浮底栏，在真机 Profile 模式核验 120 Hz 帧耗时与 Windows/Android 双后端一致性。
- **P2：物理引擎与可打断变形交互**
  - 引入 `AnalyticSpringAxis`、`ElasticSurface`、`MorphOverlayHost`（按钮 → 设置浮窗 / 卡片 → 详情页一镜到底变形），并配齐纯 Dart 物理收敛与速度连续性单测。
- **P3：公开系统 API 精修（可选）**
  - Android 端升级 API 36 公开 `ProgressStyle` Live Updates、节流线性马达触感及 ColorOS 可变字重联动。

---

## 5. 原型验证记录

独立原型位于 [`experiments/coloros_ui_demo/`](../../experiments/coloros_ui_demo/)，不修改 `apps/flutter/` 生产代码：
- `flutter analyze`：`No issues found!`
- `flutter test`：9 项单测与冒烟 widget 测试全部通过
- `flutter build macos --debug`：通过（3 个 `.frag` 着色器已编译打入 `.app`）
- `flutter build apk --release --target-platform android-arm64`：通过（15.5 MB）
