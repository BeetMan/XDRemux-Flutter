# ColorOS 17 Style Flutter UI Demo

Standalone Flutter 3.50+ prototype exploring ColorOS 17-inspired visual language, GLSL shaders, and physics for potential future adoption in XDRemux without touching production code under `apps/flutter/`.

See [`docs/research/coloros17-flutter-ui-20261226.md`](../../docs/research/coloros17-flutter-ui-20261226.md) for the full analysis and phased P0–P3 roadmap.

## What's Included

- **GLSL 460 Shaders (`shaders/`)**
  - `sdf_shadow.frag`: Analytical SDF top-lit downward Gaussian drop shadow (6.2% dark shadow in light mode / 8.2% white caustic glow in dark OLED mode) with interior cutout and ±0.5/255 anti-banding dither.
  - `bevel_rim.frag`: G2 superellipse / smooth stadium dual-pole refractive glass rim (`pow(sdf, 4.0) * 0.8 + 0.2 * sdf`).
  - `coui_glass.frag`: Dual-layer `Overlay` / `ColorDodge` + `Luminosity` glass blend shader for `ui.ImageFilter.shader` (Impeller), with single-exit `main()` for Windows shader compatibility and OpenGL ES `uv.y` flip.
- **Tokens, Typography & G2 Geometry (`lib/ui/theme/`, `lib/ui/primitives/`)**
  - `ColorOsTokens` (`ThemeExtension` with light `#F0F1F2`/`#FFFFFF` and dark OLED `#000000`/`#1A1A1A` palettes).
  - `ColorOsText`: inline proportional metric style vs `tabularFigures` counters, `formatMixedText` (Han ↔ ASCII spacing + `\u00A0` before byte/speed units), and `VisualBaselineTitle` for optical Latin/CJK title alignment.
  - `SmoothRoundedBorder` / `SmoothRoundedClipper`: pure-Dart G2 Lamé superellipse and clothoid smooth stadium paths.
  - `ColorOsGroupCard`, `ColorOsSettingRow`, `ColorOsSwitch`, `ColorOsConcentricConfirmBody` (outer `38 dp` = inner `24 dp` + inset `14 dp`), and `ColorOsFloatingBottomBar` (shared `BackdropGroup` + touch radial spotlight).
- **Physics & Interruptible Morphs (`lib/ui/motion/`)**
  - `AnalyticSpringAxis` (closed-form under-, critically-, and over-damped harmonic oscillator).
  - `CouiTouchMotionPhysics` (asymptotic 2D rubber band + area-conserving `sx * sy == 1` stretch/squeeze).
  - `DuffingCellController` (active magnetic lift + cubic-hardening Duffing rebound ripple grid).
  - `ElasticSurface` & `MorphOverlayHost` (`Ticker` + `ValueNotifier`, zero `setState` during motion, bidirectional mid-flight reversal).

## Commands

```bash
flutter pub get
flutter analyze
flutter test
flutter run -d macos
flutter build apk --release --target-platform android-arm64
```
