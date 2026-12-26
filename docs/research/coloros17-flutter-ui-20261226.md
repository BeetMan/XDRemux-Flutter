# ColorOS 17 风格控件调研与 Flutter 落地路线（2026-12-26）

参考项目：[`21Z121Z1/OPPO-RAW-MAX-Patch`](https://github.com/21Z121Z1/OPPO-RAW-MAX-Patch/releases/tag/v1.0)（应用名 **集团影像能力**，`com.imaging.capability` v1.0.0）
对应原型：[`experiments/coloros_ui_demo/`](../../experiments/coloros_ui_demo/)

## ColorOS 17 固件基准

校准样本为 OPPO Find X8 Ultra 国行固件 `PKJ110_17.0.2.300(CN01)`（Android 17，API 37）。系统相册 `com.coloros.gallery3d` 17.31.12 的 `main_tab_layout` 使用 `BottomFloatingNavigationBar`，继承自 `COUIBottomFloatingAccessoryNavigationBar`。下表的尺寸与颜色同时对照了系统设置 `com.android.settings` 17.0.0 中的 COUI 资源。

| 对象 | 固件依据 | 原型取值 |
| --- | --- | --- |
| 悬浮底栏 | `coui_bottom_floating_navigation_bar_*` | 侧键与胶囊高 56 dp，选中区域高 48 dp，容器高 88 dp。手机左右间距 16 dp，侧键与菜单至少相隔 12 dp |
| 菜单 | `BaseBottomFloatingMenuView`、`COUIBottomFloatingToolbarItemView` | 每项最宽 70 dp，项间 8 dp，两端各 12 dp，两项共 172 dp。图标 24 dp，图文间隔 2 dp，标题 10 dp，触点光斑半径 40 dp |
| 设置开关 | `COUISwitchStyle`、`bar_width`、`bar_height`、`outer_circle_width`、`circle_padding` | 轨道 44 × 24 dp，滑块直径 18 dp，内距 3 dp，行程 20 dp。关闭时使用 `coui_color_controls`，浅色 `#29000000`，深色 `#40FFFFFF` |
| 点按动效 | `COUISwitchParams`、`COUISpringForce` | 响应时间 0.4 s，回弹参数 0.3，对应阻尼比 0.7。在行程的 133/383 处，滑块宽度达到静止时的 1.3 倍 |
| 底栏玻璃 | `COUIMaterialBlurEffect.TYPE_FRAMEWORK_BOTTOM_BAR` | 浅色依次叠加 Color Dodge `#B3666666` 和 Luminosity `#99F5F5F5`。深色依次叠加 Overlay `#80666666` 和 Luminosity `#B3262626` |

原型按可用宽度收窄菜单，宽屏将整组控件居中。横滑时只预选标签，在栏内松手才切换页面。开关可点整行或直接拖动，系统中断手势时保留原值。系统栏和挖孔按当前窗口的安全区布局。

固件中的底栏模糊半径参数为 25。Flutter 使用 `ImageFilter.blur` 的 sigma 18，面板沿用底栏配色。滑动选中背景、轮廓光和投影由原型绘制。

**正式 App 校准（2026-12-27）**　主按钮和选项菜单对照同版固件的系统设置与真机截图，HDR 翻页对照 Find X8 Ultra 实装的系统相册 17.31.17。画面与交互见[工作包 F 真机验证](../validation/v1.5.0-f-coloros17.md)。

| 对象 | 系统依据 | 正式 App 取值 |
|---|---|---|
| 主按钮 | `Widget.COUI.Button.Large` 的 `drawableColor` 引用 `couiColorContainerTheme`，默认蓝为 `coui_color_container_theme_blue` | 浅色底 `#0080FF`，暗色底 `#1A8CFF`。系统「字体」页「应用」按钮中部约 `#198CFF`，上下边缘更亮。Flutter 主按钮分开绘制底色和高光，保留 48 dp 最小触控高度。 |
| 下拉选项 | `coui_popup_list_window_*` 与「自动息屏」菜单 | 常规字号下宽 168–256 dp，距屏幕边缘至少 16 dp，行高至少 40 dp。标题 16 sp，右侧 24 dp 勾选区域。 |
| 弹出列表材质 | `coui_popup_list_mix_blur_*`、`coui_popup_list_blend_blur_*` | 浅色先混入 `#99CDCDCD`，再以 Overlay 混合 `#BFEEEEEE`。暗色两层均为 `#99262626`。嵌在设置卡片上的菜单还需四周投影。 |
| 相册 HDR 切页 | `PhotoBrightenSection` 结合当前照片、滑入方向和相邻照片判断 HDR，静止后校正 | 复用原生主图和增益图，预读相邻页，仅在已显示 HDR 后保持全屏窗口模式。长按只切换同一构图的 SDR 底图。 |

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

## 2. Flutter 技术映射

独立原型共用一套 Dart 界面。Android、iOS、macOS、Windows、Linux 使用 Flutter 3.50.3，HarmonyOS 使用 Flutter OHOS 3.41.9-1.0.2。

| 模块 | 实现 | 运行时行为 |
| --- | --- | --- |
| G2 超椭圆与平滑跑道轮廓 | `buildSmoothRoundRectPath`、`SmoothRoundedBorder`、`SmoothRoundedClipper` | 全平台共用 Dart 路径 |
| 双层毛玻璃 | `BackdropGroup`、`BackdropFilter.grouped`、`ImageFilter.compose` | 支持着色器滤镜时在模糊后执行颜色混合，其余后端使用模糊和预合成色层 |
| 凝光倒角边与 SDF 投影 | `bevel_rim.frag`、`sdf_shadow.frag` | 每个表面复用着色器实例，程序不可用时由 Canvas 绘制 |
| 沉浸布局 | 全屏滚动区域、固定的边缘渐变、`MediaQuery.paddingOf` | 状态栏、挖孔和系统导航区域只影响交互控件、滚动终点和面板边界 |
| 弹性形变 | `AnalyticSpringAxis`、`CouiTouchMotionPhysics`、`DuffingCellController` | 按帧时间采样，反向变形继承速度，按住静止后停表 |
| 网格与进度 | `Flow`、`CustomPainter`、`AnimationController` | 扫选只移动图层和重绘投影，进度条跟随垂直同步，数字按整数百分比更新 |
| 排版 | `ThemeExtension<ColorOsTokens>`、`FontFeature.tabularFigures()`、`formatMixedText`、`VisualBaselineTitle` | 中英混排、计数器等宽数字和标题视觉基线共用一套规则 |

---

## 3. 平台实现要点

- **Android** 使用[边到边布局](https://developer.android.com/develop/ui/views/layout/edge-to-edge)，系统栏保持可见。Android 7 的白色导航键保留深色衬底，Android 8 起随主题切换图标明暗。Android 15 起，Flutter 渲染视图通过[公开接口](https://developer.android.com/develop/ui/views/animations/adaptive-refresh-rate)请求高刷新率。
- **iOS / iPadOS** 使用系统安全区定位标题、浮栏和弹窗。iPhone 启用 `CADisableMinimumFrameDurationOnPhone`。平板竖屏居中单栏，横屏可用宽度达到 720 dp 时显示双栏。
- **HarmonyOS** 使用 Flutter OHOS 的全屏布局。3.41 分支从注解区域提取系统栏样式时会丢失导航栏字段，应用直接提交包含两栏图标明暗的样式。宿主把返回事件交给 Flutter，优先收起活动面板。
- **桌面** 默认跟随窗口尺寸。预览按钮可将内容收至 412 dp，窗口变窄后自动铺满。键盘支持 Tab、空格、回车和 Esc。鼠标拖拽的最大位移为 7 dp，最大缩放系数为 1.045。
- **玻璃材质** 的首个 uniform 为引擎填充的 `vec2 uSize`。[Flutter 片元着色器文档](https://docs.flutter.dev/ui/design/graphics/fragment-shaders)说明了 OpenGL ES 纹理坐标方向的差异。原型取样的是前一级模糊滤镜的输出，Android OpenGL ES 实测可直接按左上原点取样。底栏的三个表面共用一个背景组，标题栏按钮在近乎不透明的渐变上直接绘制底色、投影和光边。

---

## 4. 远期分阶段规划（P0–P3）

- **P0：设计语言与排版底座（纯 Dart）**
  - 在 `apps/flutter/lib/ui/theme/` 与 `primitives/` 沉淀 `ColorOsTokens`、语义字阶、`formatMixedText`、G2 `SmoothRoundedBorder`、分组卡片和同心圆角弹窗，逐步从 `main.dart` 剥离视觉组件。
- **P1：GPU 材质层（GLSL 着色器 + 自适应毛玻璃）**
  - 接入 `sdf_shadow.frag`、`bevel_rim.frag`、`coui_glass.frag` 与 `BackdropGroup` 悬浮底栏，在真机 Profile 模式核验 120 Hz 帧耗时与 Windows/Android 双后端一致性。
- **P2：物理引擎与可打断变形交互**
  - 引入 `AnalyticSpringAxis`、`ElasticSurface`、`MorphOverlayHost`（按钮 → 设置浮窗 / 卡片 → 详情页一镜到底变形），并配齐纯 Dart 物理收敛与速度连续性单测。
- **P3：公开系统 API 精修（可选）**
  - Android 端升级 API 36 公开 `ProgressStyle` Live Updates、节流线性马达触感及 ColorOS 可变字重联动。

---

## 5. 原型验证

[运行说明](../../experiments/coloros_ui_demo/README.md)列出了各平台的构建命令和交互入口。示例素材、导入任务和文件大小均为模拟数据。

### 平台覆盖

- Flutter 3.50.3 和 Flutter OHOS 3.41.9-1.0.2 均通过静态分析及 32 项测试。覆盖系统栏明暗、挖孔横屏、平板旋转、桌面窗口缩放、键盘焦点、扫选与纵向滚动、进度暂停恢复、弹簧反向、底栏布局与横滑、开关拖动和手势取消。
- Android arm64 Release 在 API 36 和 37 模拟器验证了浅色和深色、手势导航、三键导航和横屏侧键。切换导航方式触发 Activity 重建时，接续原 Flutter 引擎和返回键处理状态。打开设置面板后切换，返回应先收起面板并保留当前标签和开关值。API 36 另验证了大字号。
- iOS 在 iPhone、iPad 模拟器验证布局和系统外观，另构建无签名设备包。macOS 构建双架构 Release 应用。
- HarmonyOS 使用 Profile HAP 在 Mate 90 Pro 和 Mate X7 模拟器验证系统栏样式和返回键，并在面板打开时切换内外屏。Windows 和 Linux 的原生 Release 构建由[独立桌面任务](../../.github/workflows/coloros-ui-demo.yml)执行。

### Android 帧耗时

同一台 Android API 36 arm64 模拟器，1080 × 2400，60 Hz，三键导航，深色模式，Impeller OpenGL ES。Profile 构建预热设置面板后，依次开合面板三次、横扫网格三次、在结果页模拟导入一次。两轮分别交换新旧版本的执行顺序。用 `FrameTiming` 记录每帧 UI 和光栅化耗时，表中单位为 ms。

| 场景 | 轮次 | 原版 UI P95 | 新版 UI P95 | 原版光栅 P95 | 新版光栅 P95 | 原版采样帧数 | 新版采样帧数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 设置面板 | 1 | 1.69 | 1.33 | 20.35 | 20.18 | 190 | 188 |
| 设置面板 | 2 | 2.84 | 1.94 | 25.51 | 23.45 | 180 | 183 |
| 网格扫选 | 1 | 2.23 | 0.78 | 20.18 | 3.77 | 134 | 134 |
| 网格扫选 | 2 | 2.55 | 0.87 | 30.28 | 19.48 | 128 | 132 |
| 模拟导入 | 1 | 1.47 | 0.72 | 21.76 | 20.90 | 60 | 173 |
| 模拟导入 | 2 | 2.57 | 1.00 | 25.34 | 14.31 | 56 | 172 |

表中原版为 `06065085`，新版为 `ed33d517`。网格扫选两轮的 UI P95 都低于 0.9 ms。导入时间保持 2.8 秒，进度条随帧绘制。采样帧数包含启动和结束时的按钮动效。

### 验证边界

模拟器光栅化受宿主机负载影响，设置面板两轮光栅 P95 仍超过 60 Hz 的单帧预算。屏幕刷新率和采样帧数均不能代替真机帧率。120 Hz、144 Hz 设备上的持续帧率和功耗需要在目标设备上测量。
