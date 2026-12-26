import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// ColorOS 17 glass presets calibrated from `COUIMaterialBlurEffect` and
/// `TYPE_FRAMEWORK_BOTTOM_BAR` / `COUIAlertDialogBuilder`.
enum ColorOsGlassPreset { floatingBar, floatingPanel, popup, dialog }

@immutable
class ColorOsGlassSpec {
  const ColorOsGlassSpec({
    required this.mixColor,
    required this.blendColor,
    required this.useColorDodge,
    required this.useLuminosity,
    required this.nativeOrder,
    required this.blurSigma,
    required this.rimTopColor,
    required this.rimMidColor,
    required this.rimBotColor,
    required this.fallbackSurface,
  });

  final Color mixColor;
  final Color blendColor;
  final bool useColorDodge;
  final bool useLuminosity;
  final bool nativeOrder;
  final double blurSigma;
  final Color rimTopColor;
  final Color rimMidColor;
  final Color rimBotColor;
  final Color fallbackSurface;

  static ColorOsGlassSpec forPreset(ColorOsGlassPreset preset, bool isDark) {
    switch (preset) {
      case ColorOsGlassPreset.floatingBar:
      case ColorOsGlassPreset.floatingPanel:
        // ColorOS 17.0.2.300 TYPE_FRAMEWORK_BOTTOM_BAR. The first
        // blend is followed by a luminosity layer in both themes.
        if (isDark) {
          return const ColorOsGlassSpec(
            mixColor: Color(0xB3262626),
            blendColor: Color(0x80666666),
            useColorDodge: false,
            useLuminosity: true,
            nativeOrder: true,
            blurSigma: 18.0,
            rimTopColor: Color(0x3AFFFFFF),
            rimMidColor: Color(0x00FFFFFF),
            rimBotColor: Color(0x30FFFFFF),
            fallbackSurface: Color(0xFF1E1E1E),
          );
        }
        return const ColorOsGlassSpec(
          mixColor: Color(0x99F5F5F5),
          blendColor: Color(0xB3666666),
          useColorDodge: true,
          useLuminosity: true,
          nativeOrder: true,
          blurSigma: 18.0,
          rimTopColor: Color(0xDCFFFFFF),
          rimMidColor: Color(0x0AFFFFFF),
          rimBotColor: Color(0xCCFFFFFF),
          fallbackSurface: Color(0xFFFFFFFF),
        );
      case ColorOsGlassPreset.popup:
        // Settings uses coui_popup_list_mix_blur_* before the overlay.
        if (isDark) {
          return const ColorOsGlassSpec(
            mixColor: Color(0x99262626),
            blendColor: Color(0x99262626),
            useColorDodge: false,
            useLuminosity: false,
            nativeOrder: false,
            blurSigma: 18,
            rimTopColor: Color(0x36FFFFFF),
            rimMidColor: Color(0x08FFFFFF),
            rimBotColor: Color(0x2EFFFFFF),
            fallbackSurface: Color(0xFF303030),
          );
        }
        return const ColorOsGlassSpec(
          mixColor: Color(0x99CDCDCD),
          blendColor: Color(0xBFEEEEEE),
          useColorDodge: false,
          useLuminosity: false,
          nativeOrder: false,
          blurSigma: 18,
          rimTopColor: Color(0xDCFFFFFF),
          rimMidColor: Color(0x08FFFFFF),
          rimBotColor: Color(0xCCFFFFFF),
          fallbackSurface: Color(0xFFF0F1F2),
        );
      case ColorOsGlassPreset.dialog:
        if (isDark) {
          return const ColorOsGlassSpec(
            mixColor: Color(0x8C777777),
            blendColor: Color(0xB2292929),
            useColorDodge: false,
            useLuminosity: false,
            nativeOrder: false,
            blurSigma: 20.0,
            rimTopColor: Color(0x36FFFFFF),
            rimMidColor: Color(0x08FFFFFF),
            rimBotColor: Color(0x2EFFFFFF),
            fallbackSurface: Color(0xFF1E1E1E),
          );
        }
        return const ColorOsGlassSpec(
          mixColor: Color(0xDC909090),
          blendColor: Color(0x509F9F9F),
          useColorDodge: true,
          useLuminosity: false,
          nativeOrder: false,
          blurSigma: 20.0,
          rimTopColor: Color(0xF5FFFFFF),
          rimMidColor: Color(0x38FFFFFF),
          rimBotColor: Color(0xEEFFFFFF),
          fallbackSurface: Color(0xFFF8F9FB),
        );
    }
  }
}

/// Singleton loader for ColorOS 17 GLSL fragment shaders.
class ColorOsShaders {
  ColorOsShaders._();

  static final ColorOsShaders instance = ColorOsShaders._();

  ui.FragmentProgram? _shadowProgram;
  ui.FragmentProgram? _rimProgram;
  ui.FragmentProgram? _glassProgram;
  late final Future<void> _ready = _loadPrograms();

  ui.FragmentProgram? get shadowProgram => _shadowProgram;
  ui.FragmentProgram? get rimProgram => _rimProgram;

  Future<void> warmUp() => _ready;

  Future<void> _loadPrograms() async {
    final programs = await Future.wait([
      _load('shaders/sdf_shadow.frag'),
      _load('shaders/bevel_rim.frag'),
      if (ui.ImageFilter.isShaderFilterSupported)
        _load('shaders/coui_glass.frag'),
    ]);
    _shadowProgram = programs[0];
    _rimProgram = programs[1];
    if (programs.length > 2) _glassProgram = programs[2];
  }

  Future<ui.FragmentProgram?> _load(String assetPath) async {
    try {
      return await ui.FragmentProgram.fromAsset(assetPath);
    } catch (e) {
      debugPrint('ColorOsShaders: failed to load $assetPath ($e)');
      return null;
    }
  }

  /// Creates and populates a `coui_glass.frag` shader for `ui.ImageFilter.shader`.
  /// Uniforms 0..1 (`uSize`) are left to Impeller.
  ui.FragmentShader? createGlassShader(ColorOsGlassSpec spec) {
    final program = _glassProgram;
    if (program == null) return null;
    try {
      final s = program.fragmentShader();
      s.setFloat(2, spec.mixColor.r);
      s.setFloat(3, spec.mixColor.g);
      s.setFloat(4, spec.mixColor.b);
      s.setFloat(5, spec.mixColor.a);
      s.setFloat(6, spec.blendColor.r);
      s.setFloat(7, spec.blendColor.g);
      s.setFloat(8, spec.blendColor.b);
      s.setFloat(9, spec.blendColor.a);
      s.setFloat(10, spec.useColorDodge ? 1.0 : 0.0);
      s.setFloat(11, spec.useLuminosity ? 1.0 : 0.0);
      s.setFloat(12, spec.nativeOrder ? 1.0 : 0.0);
      return s;
    } catch (e) {
      debugPrint('ColorOsShaders: createGlassShader failed ($e)');
      return null;
    }
  }
}
