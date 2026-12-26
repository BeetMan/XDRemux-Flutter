// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../primitives/smooth_rounded_border.dart';
import 'coloros_text.dart';

@immutable
class ColorOsTokens extends ThemeExtension<ColorOsTokens> {
  const ColorOsTokens({
    required this.background,
    required this.card,
    required this.elevated,
    required this.accent,
    required this.controls,
    required this.success,
  });

  final Color background;
  final Color card;
  final Color elevated;
  final Color accent;
  final Color controls;
  final Color success;

  static const light = ColorOsTokens(
    background: Color(0xFFF0F1F2),
    card: Color(0xFFFFFFFF),
    elevated: Color(0xFFFFFFFF),
    accent: Color(0xFF0080FF),
    controls: Color(0x29000000),
    success: Color(0xFF14773A),
  );

  static const dark = ColorOsTokens(
    background: Color(0xFF000000),
    card: Color(0xFF1A1A1A),
    elevated: Color(0xFF1E1E1E),
    accent: Color(0xFF1A8CFF),
    controls: Color(0x40FFFFFF),
    success: Color(0xFF67D882),
  );

  static ColorOsTokens of(ThemeData theme) =>
      theme.extension<ColorOsTokens>() ??
      (theme.brightness == Brightness.dark ? dark : light);

  @override
  ColorOsTokens copyWith({
    Color? background,
    Color? card,
    Color? elevated,
    Color? accent,
    Color? controls,
    Color? success,
  }) => ColorOsTokens(
    background: background ?? this.background,
    card: card ?? this.card,
    elevated: elevated ?? this.elevated,
    accent: accent ?? this.accent,
    controls: controls ?? this.controls,
    success: success ?? this.success,
  );

  @override
  ColorOsTokens lerp(ColorOsTokens? other, double t) {
    if (other == null) return this;
    return ColorOsTokens(
      background: Color.lerp(background, other.background, t)!,
      card: Color.lerp(card, other.card, t)!,
      elevated: Color.lerp(elevated, other.elevated, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      controls: Color.lerp(controls, other.controls, t)!,
      success: Color.lerp(success, other.success, t)!,
    );
  }
}

ThemeData colorOsTheme(Brightness brightness, {String? fontFamily}) {
  final dark = brightness == Brightness.dark;
  final tokens = dark ? ColorOsTokens.dark : ColorOsTokens.light;
  // Keep the vivid accent for controls. Text and filled actions use the
  // contrasting foreground/background pairs generated from the same seed.
  final scheme = ColorScheme.fromSeed(
    brightness: brightness,
    seedColor: tokens.accent,
    dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
    surface: tokens.card,
    surfaceContainerLow: dark
        ? const Color(0xFF282828)
        : const Color(0xFFF3F4F5),
    outlineVariant: dark ? const Color(0x33FFFFFF) : const Color(0x1F000000),
    onSurface: dark ? const Color(0xFFE6E6E6) : const Color(0xFF191919),
    onSurfaceVariant: dark ? const Color(0xFFB8B8B8) : const Color(0xFF585858),
  );
  const buttonStyle = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 48)),
    padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 18)),
  );
  return ThemeData(
    useMaterial3: true,
    fontFamily: fontFamily,
    colorScheme: scheme,
    extensions: [tokens],
    scaffoldBackgroundColor: tokens.background,
    dividerColor: scheme.outlineVariant,
    dividerTheme: DividerThemeData(
      color: scheme.outlineVariant,
      thickness: 0.5,
    ),
    textTheme: const TextTheme(
      titleLarge: ColorOsText.headline,
      titleMedium: ColorOsText.sectionTitle,
      titleSmall: ColorOsText.rowTitle,
      bodyMedium: ColorOsText.body,
      bodySmall: ColorOsText.caption,
    ),
    cardTheme: CardThemeData(
      color: tokens.card,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: const SmoothRoundedBorder.card(),
    ),
    dialogTheme: DialogThemeData(backgroundColor: tokens.elevated),
    filledButtonTheme: const FilledButtonThemeData(style: buttonStyle),
    outlinedButtonTheme: const OutlinedButtonThemeData(style: buttonStyle),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: tokens.accent,
      linearTrackColor: tokens.controls,
    ),
    switchTheme: SwitchThemeData(
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return null;
        return states.contains(WidgetState.selected)
            ? tokens.accent
            : tokens.controls;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.disabled) ? null : Colors.transparent,
      ),
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.disabled) ? null : Colors.white,
      ),
    ),
  );
}
