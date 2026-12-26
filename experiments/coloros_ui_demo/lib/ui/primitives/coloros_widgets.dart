import 'package:material_ui/material_ui.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../motion/elastic_surface.dart';
import '../theme/coloros_tokens.dart';
import 'smooth_shape.dart';

class ColorOsGroupHeader extends StatelessWidget {
  const ColorOsGroupHeader({
    super.key,
    required this.title,
    this.trailing,
  });

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return Padding(
      padding: EdgeInsets.only(
        left: 18,
        right: trailing == null ? 18 : 6,
        top: trailing == null ? 22 : 10,
        bottom: 8,
      ),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                title,
                style: ColorOsText.groupHeader(tokens.labelSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

class ColorOsGroupCard extends StatelessWidget {
  const ColorOsGroupCard({
    super.key,
    required this.children,
    this.cornerRadius = 24.0,
    this.color,
  });

  final List<Widget> children;
  final double cornerRadius;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return ClipPath(
      clipper: SmoothRoundedClipper(radius: cornerRadius),
      child: ColoredBox(
        color: color ?? tokens.card,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

class ColorOsDivider extends StatelessWidget {
  const ColorOsDivider({super.key, this.inset = 18.0});

  final double inset;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: inset),
      child: SizedBox(
        height: 0.5,
        child: ColoredBox(color: tokens.divider),
      ),
    );
  }
}

class ColorOsSettingRow extends StatefulWidget {
  const ColorOsSettingRow({
    super.key,
    required this.title,
    this.subtitle,
    this.value,
    this.valueStyle,
    this.titleColor,
    this.valueColor,
    this.showChevron = false,
    this.showSpinnerArrows = false,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.minHeight = 56.0,
  });

  final String title;
  final String? subtitle;
  final String? value;
  final TextStyle? valueStyle;
  final Color? titleColor;
  final Color? valueColor;
  final bool showChevron;
  final bool showSpinnerArrows;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;
  final double minHeight;

  @override
  State<ColorOsSettingRow> createState() => _ColorOsSettingRowState();
}

class _ColorOsSettingRowState extends State<ColorOsSettingRow> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    final interactive = widget.onTap != null && widget.enabled;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: interactive ? (_) => setState(() => _pressed = true) : null,
      onTapUp: interactive ? (_) => setState(() => _pressed = false) : null,
      onTapCancel: interactive ? () => setState(() => _pressed = false) : null,
      onTap: interactive ? widget.onTap : null,
      child: ColoredBox(
        color: _pressed ? tokens.pressOverlay : Colors.transparent,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: widget.minHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.title,
                        style: ColorOsText.headlineXs(
                          widget.titleColor ??
                              (widget.enabled
                                  ? tokens.labelPrimary
                                  : tokens.labelTertiary),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (widget.subtitle != null &&
                          widget.subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          widget.subtitle!,
                          style: ColorOsText.bodyS(tokens.labelSecondary),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ],
                  ),
                ),
                if (widget.value != null) ...[
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      widget.value!,
                      style:
                          widget.valueStyle ??
                          ColorOsText.bodyM(
                            widget.valueColor ?? tokens.labelSecondary,
                          ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                    ),
                  ),
                ],
                if (widget.trailing != null) ...[
                  const SizedBox(width: 8),
                  widget.trailing!,
                ],
                if (widget.showSpinnerArrows || widget.showChevron) ...[
                  const SizedBox(width: 6),
                  CustomPaint(
                    size: const Size(14, 14),
                    painter: _ArrowPainter(
                      color: tokens.labelSecondary.withValues(alpha: 0.72),
                      isSpinner: widget.showSpinnerArrows,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ArrowPainter extends CustomPainter {
  const _ArrowPainter({required this.color, required this.isSpinner});

  final Color color;
  final bool isSpinner;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width;
    final h = size.height;
    if (isSpinner) {
      final up = Path()
        ..moveTo(w * 0.22, h * 0.34)
        ..lineTo(w * 0.50, h * 0.08)
        ..lineTo(w * 0.78, h * 0.34);
      final down = Path()
        ..moveTo(w * 0.22, h * 0.66)
        ..lineTo(w * 0.50, h * 0.92)
        ..lineTo(w * 0.78, h * 0.66);
      canvas.drawPath(up, paint);
      canvas.drawPath(down, paint);
    } else {
      final p = Path()
        ..moveTo(w * 0.30, h * 0.20)
        ..lineTo(w * 0.68, h * 0.50)
        ..lineTo(w * 0.30, h * 0.80);
      canvas.drawPath(p, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ArrowPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.isSpinner != isSpinner;
}

class ColorOsSwitch extends StatelessWidget {
  const ColorOsSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    final trackColor = value
        ? tokens.primary
        : (tokens.isDark ? const Color(0x33FFFFFF) : const Color(0x24000000));

    return GestureDetector(
      onTap: enabled ? () => onChanged(!value) : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        width: 50,
        height: 30,
        padding: const EdgeInsets.all(2.5),
        decoration: BoxDecoration(
          color: enabled ? trackColor : trackColor.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(15),
        ),
        child: AnimatedAlign(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            width: 25,
            height: 25,
            decoration: BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.14),
                  blurRadius: 4,
                  offset: const Offset(0, 1.5),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ColorOsSwitchRow extends StatelessWidget {
  const ColorOsSwitchRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ColorOsSettingRow(
      title: title,
      subtitle: subtitle,
      enabled: enabled,
      onTap: enabled ? () => onChanged(!value) : null,
      trailing: ColorOsSwitch(
        value: value,
        onChanged: onChanged,
        enabled: enabled,
      ),
    );
  }
}

/// ColorOS 17 Gallery concentric bottom confirmation dialog body:
/// outer radius `38 dp` = inner pill radius `24 dp` + horizontal/bottom inset `14 dp`.
class ColorOsConcentricConfirmBody extends StatelessWidget {
  const ColorOsConcentricConfirmBody({
    super.key,
    required this.title,
    required this.message,
    required this.positiveText,
    required this.negativeText,
    this.destructive = false,
    required this.onCancel,
    required this.onConfirm,
  });

  final String title;
  final String message;
  final String positiveText;
  final String negativeText;
  final bool destructive;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    final pillBg = tokens.buttonSubBg;
    final positiveColor = destructive ? tokens.error : tokens.primary;

    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 24, 0, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              title,
              style: ColorOsText.headlineS(tokens.labelPrimary),
              textAlign: TextAlign.center,
            ),
          ),
          if (message.isNotEmpty) ...[
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                message,
                style: ColorOsText.bodyM(tokens.labelSecondary).copyWith(
                  height: 1.5,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ],
          const SizedBox(height: 22),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              children: [
                Expanded(
                  child: ElasticSurface(
                    onTap: onCancel,
                    pressScale: 0.96,
                    enableDragDeform: false,
                    child: ClipPath(
                      clipper: const SmoothRoundedClipper(radius: 24),
                      child: ColoredBox(
                        color: pillBg,
                        child: SizedBox(
                          height: 48,
                          child: Center(
                            child: Text(
                              negativeText,
                              style: ColorOsText.buttonMedium(
                                tokens.labelPrimary,
                              ),
                              maxLines: 1,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElasticSurface(
                    onTap: onConfirm,
                    pressScale: 0.96,
                    enableDragDeform: false,
                    child: ClipPath(
                      clipper: const SmoothRoundedClipper(radius: 24),
                      child: ColoredBox(
                        color: pillBg,
                        child: SizedBox(
                          height: 48,
                          child: Center(
                            child: Text(
                              positiveText,
                              style: ColorOsText.buttonMedium(positiveColor),
                              maxLines: 1,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Circular frosted icon button matching ColorOS 17 bottom/top accessory controls.
class ColorOsIconCircle extends StatelessWidget {
  const ColorOsIconCircle({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.size = 48.0,
    this.useBackdropGroup = false,
    this.iconColor,
    this.enableDragDeform = true,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;
  final double size;
  final bool useBackdropGroup;
  final Color? iconColor;
  final bool enableDragDeform;

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return ElasticSurface(
      onTap: onTap,
      semanticLabel: tooltip,
      enableDragDeform: enableDragDeform,
      child: SizedBox(
        width: size,
        height: size,
        child: FrostedSurface(
          radius: size * 0.5,
          isDark: tokens.isDark,
          preset: ColorOsGlassPreset.floatingBar,
          useBackdropGroup: useBackdropGroup,
          child: Center(
            child: Icon(
              icon,
              size: 22,
              color: iconColor ?? tokens.labelPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

/// Single [BackdropGroup] hosting left Settings circle + center 2-tab frosted
/// capsule with sliding highlight & radial touch spotlight + right `+` circle.
class ColorOsFloatingBottomBar extends StatefulWidget {
  const ColorOsFloatingBottomBar({
    super.key,
    required this.selectedIndex,
    required this.onSelect,
    required this.onSettingsTap,
    required this.onAddTap,
    this.settingsKey,
    this.addKey,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback onSettingsTap;
  final VoidCallback onAddTap;
  final GlobalKey? settingsKey;
  final GlobalKey? addKey;

  @override
  State<ColorOsFloatingBottomBar> createState() =>
      _ColorOsFloatingBottomBarState();
}

class _ColorOsFloatingBottomBarState extends State<ColorOsFloatingBottomBar> {
  final ValueNotifier<Offset?> _spotlight = ValueNotifier<Offset?>(null);

  @override
  void dispose() {
    _spotlight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    const tabs = <(IconData, String)>[
      (Icons.auto_fix_high_rounded, '转换'),
      (Icons.photo_library_rounded, '结果'),
    ];

    return BackdropGroup(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            KeyedSubtree(
              key: widget.settingsKey,
              child: ColorOsIconCircle(
                icon: Icons.tune_rounded,
                tooltip: '设置',
                useBackdropGroup: true,
                onTap: widget.onSettingsTap,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 210),
                child: Listener(
                  onPointerDown: (e) => _spotlight.value = e.localPosition,
                  onPointerMove: (e) => _spotlight.value = e.localPosition,
                  onPointerUp: (_) => _spotlight.value = null,
                  onPointerCancel: (_) => _spotlight.value = null,
                  child: SizedBox(
                    height: 58,
                    child: FrostedSurface(
                      radius: 29,
                      isDark: tokens.isDark,
                      preset: ColorOsGlassPreset.floatingBar,
                      useBackdropGroup: true,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          // Radial touch spotlight following the finger.
                          ValueListenableBuilder<Offset?>(
                            valueListenable: _spotlight,
                            builder: (context, pos, _) {
                              if (pos == null) return const SizedBox.shrink();
                              return IgnorePointer(
                                child: CustomPaint(
                                  painter: _SpotlightPainter(
                                    center: pos,
                                    color: tokens.primary.withValues(
                                      alpha: tokens.isDark ? 0.34 : 0.22,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: LayoutBuilder(
                              builder: (context, constraints) {
                                final tabW = constraints.maxWidth / tabs.length;
                                return Stack(
                                  children: [
                                    // Sliding concentric capsule indicator (outer 29 - pad 4 = inner 25).
                                    AnimatedPositioned(
                                      duration: const Duration(
                                        milliseconds: 280,
                                      ),
                                      curve: Curves.easeOutCubic,
                                      left: widget.selectedIndex * tabW,
                                      top: 0,
                                      bottom: 0,
                                      width: tabW,
                                      child: ClipPath(
                                        clipper: const SmoothRoundedClipper(
                                          radius: 25,
                                        ),
                                        child: ColoredBox(
                                          color: tokens.isDark
                                              ? const Color(0x28FFFFFF)
                                              : const Color(0x16000000),
                                        ),
                                      ),
                                    ),
                                    Row(
                                      children: [
                                        for (var i = 0; i < tabs.length; i++)
                                          Expanded(
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap: () => widget.onSelect(i),
                                              child: Column(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                children: [
                                                  Icon(
                                                    tabs[i].$1,
                                                    size: 20,
                                                    color:
                                                        widget.selectedIndex ==
                                                            i
                                                        ? tokens.primary
                                                        : tokens.labelSecondary,
                                                  ),
                                                  const SizedBox(height: 1),
                                                  Text(
                                                    tabs[i].$2,
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      fontWeight:
                                                          widget.selectedIndex ==
                                                              i
                                                          ? FontWeight.w600
                                                          : FontWeight.w500,
                                                      color:
                                                          widget.selectedIndex ==
                                                              i
                                                          ? tokens.primary
                                                          : tokens
                                                                .labelSecondary,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ],
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            KeyedSubtree(
              key: widget.addKey,
              child: ColorOsIconCircle(
                icon: Icons.add_rounded,
                tooltip: '模拟导入',
                useBackdropGroup: true,
                onTap: widget.onAddTap,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SpotlightPainter extends CustomPainter {
  const _SpotlightPainter({required this.center, required this.color});

  final Offset center;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..shader = RadialGradient(
        colors: [color, color.withValues(alpha: 0.0)],
      ).createShader(Rect.fromCircle(center: center, radius: 64));
    canvas.drawCircle(center, 64, paint);
  }

  @override
  bool shouldRepaint(covariant _SpotlightPainter oldDelegate) =>
      oldDelegate.center != center || oldDelegate.color != color;
}
