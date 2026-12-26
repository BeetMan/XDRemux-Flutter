import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../material.dart';

/// ColorOS 17 / COUI 17 design tokens exposed via [ThemeExtension].
@immutable
class ColorOsTokens extends ThemeExtension<ColorOsTokens> {
  const ColorOsTokens({
    required this.isDark,
    required this.backgroundWithCard,
    required this.background,
    required this.card,
    required this.elevated,
    required this.labelPrimary,
    required this.labelPrimaryVariant,
    required this.labelSecondary,
    required this.labelTertiary,
    required this.onPrimary,
    required this.primary,
    required this.primaryDisabled,
    required this.controls,
    required this.pressOverlay,
    required this.buttonSubBg,
    required this.chipGroupBg,
    required this.divider,
    required this.error,
    required this.success,
    required this.onImageScrim,
  });

  final bool isDark;
  final Color backgroundWithCard;
  final Color background;
  final Color card;
  final Color elevated;
  final Color labelPrimary;
  final Color labelPrimaryVariant;
  final Color labelSecondary;
  final Color labelTertiary;
  final Color onPrimary;
  final Color primary;
  final Color primaryDisabled;
  final Color controls;
  final Color pressOverlay;
  final Color buttonSubBg;
  final Color chipGroupBg;
  final Color divider;
  final Color error;
  final Color success;
  final Color onImageScrim;

  static const ColorOsTokens light = ColorOsTokens(
    isDark: false,
    backgroundWithCard: Color(0xFFF0F1F2),
    background: Color(0xFFFFFFFF),
    card: Color(0xFFFFFFFF),
    elevated: Color(0xFFFFFFFF),
    labelPrimary: Color(0xE6000000),
    labelPrimaryVariant: Color(0xB8000000),
    labelSecondary: Color(0x8A000000),
    labelTertiary: Color(0x42000000),
    onPrimary: Color(0xFFFFFFFF),
    primary: Color(0xFF0080FF),
    primaryDisabled: Color(0x4D0080FF),
    controls: Color(0x29000000),
    pressOverlay: Color(0x14000000),
    buttonSubBg: Color(0x12000000),
    chipGroupBg: Color(0xFFE5E6E8),
    divider: Color(0x1F000000),
    error: Color(0xFFDB382C),
    success: Color(0xFF00BD13),
    onImageScrim: Color(0x73000000),
  );

  static const ColorOsTokens dark = ColorOsTokens(
    isDark: true,
    backgroundWithCard: Color(0xFF000000),
    background: Color(0xFF000000),
    card: Color(0xFF1A1A1A),
    elevated: Color(0xFF1E1E1E),
    labelPrimary: Color(0xE6FFFFFF),
    labelPrimaryVariant: Color(0xB8FFFFFF),
    labelSecondary: Color(0x8AFFFFFF),
    labelTertiary: Color(0x4DFFFFFF),
    onPrimary: Color(0xFFFFFFFF),
    primary: Color(0xFF1A8CFF),
    primaryDisabled: Color(0x4D1A8CFF),
    controls: Color(0x40FFFFFF),
    pressOverlay: Color(0x26FFFFFF),
    buttonSubBg: Color(0x24FFFFFF),
    chipGroupBg: Color(0x33202020),
    divider: Color(0x33FFFFFF),
    error: Color(0xFFFF6C61),
    success: Color(0xFF24B232),
    onImageScrim: Color(0x99000000),
  );

  static ColorOsTokens of(BuildContext context) {
    final ext = Theme.of(context).extension<ColorOsTokens>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  static ThemeData buildTheme({required bool isDark}) {
    final tokens = isDark ? dark : light;
    final colorScheme = ColorScheme.fromSeed(
      seedColor: tokens.primary,
      brightness: isDark ? Brightness.dark : Brightness.light,
      surface: tokens.backgroundWithCard,
      primary: tokens.primary,
      error: tokens.error,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: isDark ? Brightness.dark : Brightness.light,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: tokens.backgroundWithCard,
      extensions: <ThemeExtension<dynamic>>[tokens],
    );
  }

  @override
  ColorOsTokens copyWith({
    bool? isDark,
    Color? backgroundWithCard,
    Color? background,
    Color? card,
    Color? elevated,
    Color? labelPrimary,
    Color? labelPrimaryVariant,
    Color? labelSecondary,
    Color? labelTertiary,
    Color? onPrimary,
    Color? primary,
    Color? primaryDisabled,
    Color? controls,
    Color? pressOverlay,
    Color? buttonSubBg,
    Color? chipGroupBg,
    Color? divider,
    Color? error,
    Color? success,
    Color? onImageScrim,
  }) {
    return ColorOsTokens(
      isDark: isDark ?? this.isDark,
      backgroundWithCard: backgroundWithCard ?? this.backgroundWithCard,
      background: background ?? this.background,
      card: card ?? this.card,
      elevated: elevated ?? this.elevated,
      labelPrimary: labelPrimary ?? this.labelPrimary,
      labelPrimaryVariant: labelPrimaryVariant ?? this.labelPrimaryVariant,
      labelSecondary: labelSecondary ?? this.labelSecondary,
      labelTertiary: labelTertiary ?? this.labelTertiary,
      onPrimary: onPrimary ?? this.onPrimary,
      primary: primary ?? this.primary,
      primaryDisabled: primaryDisabled ?? this.primaryDisabled,
      controls: controls ?? this.controls,
      pressOverlay: pressOverlay ?? this.pressOverlay,
      buttonSubBg: buttonSubBg ?? this.buttonSubBg,
      chipGroupBg: chipGroupBg ?? this.chipGroupBg,
      divider: divider ?? this.divider,
      error: error ?? this.error,
      success: success ?? this.success,
      onImageScrim: onImageScrim ?? this.onImageScrim,
    );
  }

  @override
  ColorOsTokens lerp(ThemeExtension<ColorOsTokens>? other, double t) {
    if (other is! ColorOsTokens) return this;
    return ColorOsTokens(
      isDark: t < 0.5 ? isDark : other.isDark,
      backgroundWithCard: Color.lerp(
        backgroundWithCard,
        other.backgroundWithCard,
        t,
      )!,
      background: Color.lerp(background, other.background, t)!,
      card: Color.lerp(card, other.card, t)!,
      elevated: Color.lerp(elevated, other.elevated, t)!,
      labelPrimary: Color.lerp(labelPrimary, other.labelPrimary, t)!,
      labelPrimaryVariant: Color.lerp(
        labelPrimaryVariant,
        other.labelPrimaryVariant,
        t,
      )!,
      labelSecondary: Color.lerp(labelSecondary, other.labelSecondary, t)!,
      labelTertiary: Color.lerp(labelTertiary, other.labelTertiary, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      primaryDisabled: Color.lerp(primaryDisabled, other.primaryDisabled, t)!,
      controls: Color.lerp(controls, other.controls, t)!,
      pressOverlay: Color.lerp(pressOverlay, other.pressOverlay, t)!,
      buttonSubBg: Color.lerp(buttonSubBg, other.buttonSubBg, t)!,
      chipGroupBg: Color.lerp(chipGroupBg, other.chipGroupBg, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      error: Color.lerp(error, other.error, t)!,
      success: Color.lerp(success, other.success, t)!,
      onImageScrim: Color.lerp(onImageScrim, other.onImageScrim, t)!,
    );
  }
}

/// ColorOS 17 typography helpers and mixed CJK/Latin formatting rules.
class ColorOsText {
  const ColorOsText._();

  static const double fontMetricsHeight = 1.1719;
  static const String nonBreakingSpace = '\u00A0';

  static TextStyle displayS(Color color) => TextStyle(
    fontSize: 32,
    fontWeight: FontWeight.w600,
    height: 1.2322 * fontMetricsHeight,
    letterSpacing: -0.30,
    color: color,
  );

  static TextStyle headlineS(Color color) => TextStyle(
    fontSize: 18,
    fontWeight: FontWeight.w600,
    height: 1.1429 * fontMetricsHeight,
    color: color,
  );

  static TextStyle headlineXs(Color color) => TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w500,
    height: 1.158 * fontMetricsHeight,
    color: color,
  );

  static TextStyle bodyM(Color color) => TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.w400,
    height: 1.2245 * fontMetricsHeight,
    color: color,
  );

  static TextStyle bodyS(Color color) => TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w400,
    height: 1.1739 * fontMetricsHeight,
    color: color,
  );

  static TextStyle groupHeader(Color color) => TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w500,
    height: 1.1739 * fontMetricsHeight,
    color: color,
  );

  static TextStyle buttonMedium(Color color) => TextStyle(
    fontSize: 14,
    fontWeight: FontWeight.w500,
    height: 1.2245 * fontMetricsHeight,
    color: color,
  );

  /// Proportional inline numeric readout (tighter tracking, no wide decimal dots).
  static TextStyle metricInline(Color color, {double size = 14}) => TextStyle(
    fontSize: size,
    fontWeight: FontWeight.w500,
    height: 1.2245 * fontMetricsHeight,
    letterSpacing: -0.011 * size,
    color: color,
  );

  /// Tabular numeric counter for live percentages and aligned columns.
  static TextStyle tabularCounter(
    Color color, {
    double size = 12,
    FontWeight weight = FontWeight.w500,
  }) => TextStyle(
    fontSize: size,
    fontWeight: weight,
    height: 1.1739 * fontMetricsHeight,
    fontFeatures: const <ui.FontFeature>[ui.FontFeature.tabularFigures()],
    color: color,
  );

  static final RegExp _numberUnitSpace = RegExp(
    r'(?<=\d) +(?=(?:GB/s|MB/s|KB/s|B/s|[KMGT]B|B)(?![A-Za-z0-9]))',
  );
  static final RegExp _hanThenAscii = RegExp(
    r'(?<=[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF])(?=[A-Za-z0-9])',
  );
  static final RegExp _asciiThenHan = RegExp(
    r'(?<=[A-Za-z0-9])(?=[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF])',
  );
  static final RegExp _hasHan = RegExp(
    r'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]',
  );

  /// Inserts NBSP between numbers and units (`25.4 MB` -> `25.4\u00A0MB`) and
  /// a single regular space at adjacent Han ↔ ASCII alphanumeric boundaries
  /// without disturbing CJK punctuation (`「JXL」` stays untouched).
  static String formatMixedText(String text) {
    final unitSafe = text.contains(' ')
        ? text.replaceAll(_numberUnitSpace, nonBreakingSpace)
        : text;
    if (!_hasHan.hasMatch(unitSafe)) return unitSafe;
    final spaced = unitSafe.replaceAll(_hanThenAscii, ' ');
    return spaced.replaceAll(_asciiThenHan, ' ');
  }
}

/// Pins a single-line large title's visual glyph ink bottom to a fixed row
/// inside a [slotHeight] slot so Latin ("HDR Lab") and CJK ("结果") never jump
/// vertically when switching tabs.
class VisualBaselineTitle extends StatelessWidget {
  const VisualBaselineTitle({
    super.key,
    required this.text,
    required this.style,
    this.slotHeight = 48.0,
  });

  final String text;
  final TextStyle style;
  final double slotHeight;

  @override
  Widget build(BuildContext context) {
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(
      context,
    ).clamp(minScaleFactor: 1.0, maxScaleFactor: 1.35);

    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();

    final capPainter = TextPainter(
      text: TextSpan(text: 'H', style: style),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();

    final alphabeticBaseline = painter.computeDistanceToActualBaseline(
      TextBaseline.alphabetic,
    );
    final capBaseline = capPainter.computeDistanceToActualBaseline(
      TextBaseline.alphabetic,
    );
    final capBoxes = capPainter.getBoxesForSelection(
      const TextSelection(baseOffset: 0, extentOffset: 1),
    );
    final capHeight = capBoxes.isNotEmpty
        ? (capBoxes.first.bottom - capBoxes.first.top).clamp(1.0, slotHeight)
        : (style.fontSize ?? 32.0) * 0.72;
    final capBottomOffset = capBoxes.isNotEmpty
        ? capBoxes.first.bottom - capBaseline
        : 0.0;

    final targetInkBottom = (slotHeight + capHeight) * 0.5;
    final dy = targetInkBottom - alphabeticBaseline - capBottomOffset;

    painter.dispose();
    capPainter.dispose();

    return SizedBox(
      height: slotHeight,
      child: ClipRect(
        clipBehavior: Clip.none,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.topLeft,
          children: [
            Positioned(
              top: dy,
              left: 0,
              right: 0,
              child: Text(
                text,
                style: style,
                textScaler: textScaler,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
