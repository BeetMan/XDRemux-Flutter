import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../material.dart';
import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../motion/elastic_surface.dart';
import '../theme/coloros_tokens.dart';
import 'coloros_action.dart';
import 'smooth_shape.dart';

class ColorOsGroupHeader extends StatelessWidget {
  const ColorOsGroupHeader({super.key, required this.title, this.trailing});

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
                maxLines: 2,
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
      child: SizedBox(height: 0.5, child: ColoredBox(color: tokens.divider)),
    );
  }
}

class ColorOsSettingRow extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return ColorOsAction(
      onTap: enabled ? onTap : null,
      highlightPress: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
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
                      title,
                      style: ColorOsText.headlineXs(
                        titleColor ??
                            (enabled
                                ? tokens.labelPrimary
                                : tokens.labelTertiary),
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: ColorOsText.bodyS(tokens.labelSecondary),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              if (value != null) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    value!,
                    style:
                        valueStyle ??
                        ColorOsText.bodyM(valueColor ?? tokens.labelSecondary),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                  ),
                ),
              ],
              if (trailing != null) ...[const SizedBox(width: 8), trailing!],
              if (showSpinnerArrows || showChevron) ...[
                const SizedBox(width: 6),
                CustomPaint(
                  size: const Size(14, 14),
                  painter: _ArrowPainter(
                    color: tokens.labelSecondary.withValues(alpha: 0.72),
                    isSpinner: showSpinnerArrows,
                  ),
                ),
              ],
            ],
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

class ColorOsSwitch extends StatefulWidget {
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
  State<ColorOsSwitch> createState() => _ColorOsSwitchState();
}

class _ColorOsSwitchState extends State<ColorOsSwitch>
    with SingleTickerProviderStateMixin {
  static const _track = Size(44, 24);
  static final _toggle = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 400),
    bounce: 0.3,
  );
  late final _position = AnimationController.unbounded(
    vsync: this,
    value: widget.value ? 1 : 0,
  );
  bool _dragging = false;

  @override
  void didUpdateWidget(ColorOsSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value ||
        oldWidget.enabled != widget.enabled) {
      _dragging = false;
      _settle();
    }
  }

  void _settle() {
    final target = widget.value ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context) || _position.value == target) {
      _position.value = target;
      return;
    }
    _position.animateWith(
      SpringSimulation(
        _toggle,
        _position.value,
        target,
        _position.velocity,
        snapToEnd: true,
        tolerance: const Tolerance(distance: 0.002, velocity: 0.04),
      ),
    );
  }

  void _dragTo(Offset point) {
    _dragging = true;
    _position.value = (point.dx / _track.width).clamp(0.0, 1.0);
  }

  void _endDrag({required bool commit}) {
    if (!_dragging) return;
    _dragging = false;
    final value = _position.value >= 0.5;
    if (commit && value != widget.value) widget.onChanged(value);
    // The parent owns the value. A rejected change slides back as well.
    _settle();
  }

  @override
  void dispose() {
    _position.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ColorOsTokens.of(context);
    return Semantics(
      toggled: widget.value,
      enabled: widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTap: widget.enabled ? () => widget.onChanged(!widget.value) : null,
        onHorizontalDragStart: widget.enabled
            ? (d) => _dragTo(d.localPosition)
            : null,
        onHorizontalDragUpdate: widget.enabled
            ? (d) => _dragTo(d.localPosition)
            : null,
        onHorizontalDragEnd: widget.enabled
            ? (_) => _endDrag(commit: true)
            : null,
        // An accepted drag can end on a system pointer cancellation.
        child: Listener(
          onPointerCancel: (_) => _endDrag(commit: false),
          child: RepaintBoundary(
            child: CustomPaint(
              size: _track,
              painter: _SwitchPainter(
                _position,
                tokens.controls,
                widget.enabled ? tokens.primary : tokens.primaryDisabled,
                widget.enabled,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SwitchPainter extends CustomPainter {
  _SwitchPainter(this.position, this.off, this.on, this.enabled)
    : super(repaint: position);

  final Animation<double> position;
  final Color off;
  final Color on;
  final bool enabled;

  @override
  void paint(Canvas canvas, Size size) {
    final t = position.value.clamp(0.0, 1.0);
    final paint = Paint()..color = Color.lerp(off, on, t)!;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Offset.zero & size,
        Radius.circular(size.height / 2),
      ),
      paint,
    );

    // COUISwitch reaches 1.3x thumb width at 133/383 of its travel.
    const peak = 133 / 383;
    final stretch = t < peak ? t / peak : (1 - t) / (1 - peak);
    const inset = 3.0;
    final diameter = size.height - 2 * inset;
    final thumb = Rect.fromLTWH(
      inset + (size.width - size.height) * position.value,
      inset,
      diameter * (1 + 0.3 * stretch),
      diameter,
    );
    paint.color = enabled ? Colors.white : const Color(0x8AFFFFFF);
    canvas.drawRRect(
      RRect.fromRectAndRadius(thumb, Radius.circular(diameter / 2)),
      paint,
    );
  }

  @override
  bool shouldRepaint(_SwitchPainter oldDelegate) =>
      position != oldDelegate.position ||
      off != oldDelegate.off ||
      on != oldDelegate.on ||
      enabled != oldDelegate.enabled;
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
    return MergeSemantics(
      child: ColorOsSettingRow(
        title: title,
        subtitle: subtitle,
        enabled: enabled,
        onTap: enabled ? () => onChanged(!value) : null,
        trailing: ColorOsSwitch(
          value: value,
          onChanged: onChanged,
          enabled: enabled,
        ),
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
      padding: const EdgeInsets.fromLTRB(0, 14, 0, 14),
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  children: [
                    Text(
                      title,
                      style: ColorOsText.headlineS(tokens.labelPrimary),
                      textAlign: TextAlign.center,
                    ),
                    if (message.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        message,
                        style: ColorOsText.bodyM(
                          tokens.labelSecondary,
                        ).copyWith(height: 1.5),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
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
    this.size = 56.0,
    this.blurEnabled = true,
    this.iconColor,
    this.enableDragDeform = true,
  });

  final IconData icon;
  final VoidCallback onTap;
  final String? tooltip;
  final double size;
  final bool blurEnabled;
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
          blurEnabled: blurEnabled,
          child: Center(
            child: Icon(
              icon,
              size: size >= 56 ? 24 : 22,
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
    required this.accessory,
    this.settingsKey,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final VoidCallback onSettingsTap;
  final Widget accessory;
  final GlobalKey? settingsKey;

  @override
  State<ColorOsFloatingBottomBar> createState() =>
      _ColorOsFloatingBottomBarState();
}

class _ColorOsFloatingBottomBarState extends State<ColorOsFloatingBottomBar> {
  static const _tabs = <(IconData, String)>[
    (Icons.auto_fix_high_rounded, '转换'),
    (Icons.photo_library_rounded, '结果'),
  ];
  final ValueNotifier<Offset?> _spotlight = ValueNotifier<Offset?>(null);
  int? _preview;

  @override
  void dispose() {
    _spotlight.dispose();
    super.dispose();
  }

  void _previewAt(Offset position, Size size) {
    final next = (Offset.zero & size).contains(position)
        ? (position.dx / size.width * _tabs.length).floor()
        : null;
    if (next != _preview) setState(() => _preview = next);
  }

  void _endDrag({required bool commit}) {
    final index = _preview;
    if (index == null) return;
    setState(() => _preview = null);
    if (commit && index != widget.selectedIndex) widget.onSelect(index);
  }

  @override
  Widget build(BuildContext context) {
    return BackdropGroup(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            KeyedSubtree(
              key: widget.settingsKey,
              child: ColorOsIconCircle(
                icon: Icons.tune_rounded,
                tooltip: '设置',
                onTap: widget.onSettingsTap,
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: SizedBox(
                // Two items up to 70 dp, an 8 dp gap and 12 dp side padding.
                width: 172,
                height: 56,
                child: LayoutBuilder(builder: _buildMenu),
              ),
            ),
            const SizedBox(width: 12),
            widget.accessory,
          ],
        ),
      ),
    );
  }

  Widget _buildMenu(BuildContext context, BoxConstraints constraints) {
    final tokens = ColorOsTokens.of(context);
    final size = constraints.biggest;
    final active = _preview ?? widget.selectedIndex;
    // The selection mask extends 8 dp beyond the item on each side.
    final step = (size.width - 16) / _tabs.length;
    final maskWidth = step + 8;
    return Listener(
      onPointerDown: (e) => _spotlight.value = e.localPosition,
      onPointerMove: (e) => _spotlight.value = e.localPosition,
      onPointerUp: (_) => _spotlight.value = null,
      onPointerCancel: (_) {
        _spotlight.value = null;
        _endDrag(commit: false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onHorizontalDragStart: (d) => _previewAt(d.localPosition, size),
        onHorizontalDragUpdate: (d) => _previewAt(d.localPosition, size),
        onHorizontalDragEnd: (_) => _endDrag(commit: true),
        child: FrostedSurface(
          radius: 28,
          isDark: tokens.isDark,
          child: CustomPaint(
            painter: _SpotlightPainter(_spotlight),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  top: 4,
                  bottom: 4,
                  left: 4,
                  width: maskWidth,
                  child: AnimatedSlide(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    offset: Offset(active * step / maskWidth, 0),
                    child: ClipPath(
                      clipper: const SmoothRoundedClipper(radius: 24),
                      child: ColoredBox(color: tokens.pressOverlay),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      for (var i = 0; i < _tabs.length; i++)
                        Expanded(child: _tab(tokens, i, active == i)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _tab(ColorOsTokens tokens, int index, bool active) {
    final tab = _tabs[index];
    final color = active ? tokens.labelPrimary : tokens.labelPrimaryVariant;
    return ColorOsAction(
      selected: widget.selectedIndex == index,
      radius: 24,
      onTap: () => widget.onSelect(index),
      child: Column(
        children: [
          const SizedBox(height: 4),
          Icon(tab.$1, size: 24, color: color),
          const SizedBox(height: 2),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                tab.$2,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: color,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SpotlightPainter extends CustomPainter {
  _SpotlightPainter(this.position) : super(repaint: position);

  final ValueNotifier<Offset?> position;

  @override
  void paint(Canvas canvas, Size size) {
    final center = position.value;
    if (center == null) return;
    const radius = 40.0;
    final paint = Paint()
      ..shader = const RadialGradient(
        colors: [Color(0x26FFFFFF), Color(0x00FFFFFF)],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, paint);
  }

  @override
  bool shouldRepaint(_SpotlightPainter oldDelegate) =>
      oldDelegate.position != position;
}
