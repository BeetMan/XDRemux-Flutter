// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';

import '../motion/reduce_motion.dart';
import '../theme/coloros_theme.dart';

class ColorOsSwitch extends StatefulWidget {
  const ColorOsSwitch({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;

  bool get enabled => onChanged != null;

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
    if (reduceMotionOf(context) || _position.value == target) {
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
    if (!widget.enabled) return;
    _dragging = true;
    _position.value =
        ((point.dx - _track.height / 2) / (_track.width - _track.height)).clamp(
          0.0,
          1.0,
        );
  }

  void _endDrag({required bool commit}) {
    if (!_dragging) return;
    _dragging = false;
    final value = _position.value >= 0.5;
    if (commit && value != widget.value) widget.onChanged?.call(value);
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
    final tokens = ColorOsTokens.of(Theme.of(context));
    return Semantics(
      toggled: widget.value,
      enabled: widget.enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTap: widget.enabled
            ? () => widget.onChanged?.call(!widget.value)
            : null,
        onHorizontalDragStart: widget.enabled
            ? (d) => _dragTo(d.localPosition)
            : null,
        onHorizontalDragUpdate: widget.enabled
            ? (d) => _dragTo(d.localPosition)
            : null,
        onHorizontalDragEnd: widget.enabled
            ? (_) => _endDrag(commit: true)
            : null,
        onHorizontalDragCancel: widget.enabled
            ? () => _endDrag(commit: false)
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
                widget.enabled ? tokens.accent : tokens.accent.withAlpha(77),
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

/// One focus target for the whole setting. Only the thumb handles horizontal
/// drags, leaving vertical gestures to the surrounding settings list.
class ColorOsSwitchRow extends StatelessWidget {
  const ColorOsSwitchRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final Widget title;
  final Widget? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = onChanged != null;
    final colors = theme.colorScheme;
    void toggle() => onChanged?.call(!value);

    return MergeSemantics(
      child: Semantics(
        enabled: enabled,
        toggled: value,
        onTap: enabled ? toggle : null,
        child: InkWell(
          onTap: enabled ? toggle : null,
          excludeFromSemantics: true,
          borderRadius: BorderRadius.circular(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        DefaultTextStyle.merge(
                          style: theme.textTheme.titleSmall?.copyWith(
                            color: enabled
                                ? colors.onSurface
                                : theme.disabledColor,
                          ),
                          child: title,
                        ),
                        if (subtitle != null) ...[
                          const SizedBox(height: 3),
                          DefaultTextStyle.merge(
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                            child: subtitle!,
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  ExcludeSemantics(
                    child: ColorOsSwitch(value: value, onChanged: onChanged),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
