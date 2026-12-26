// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/coloros_text.dart';
import 'smooth_rounded_border.dart';

enum ColorOsButtonTone { primary, secondary, destructive }

/// Evenly sized actions. A four-button result forms two pairs on a phone.
class ColorOsButtonGroup extends StatelessWidget {
  const ColorOsButtonGroup({super.key, required this.children});

  final List<ColorOsButton> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    const gap = 8.0;
    final scale = MediaQuery.textScalerOf(context).scale(15) / 15;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final capacity = ((width + gap) / (112 * scale + gap)).floor();
        final rows = (children.length / capacity.clamp(1, children.length))
            .ceil();
        final columns = (children.length / rows).ceil();
        final cellWidth = (width - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final button in children)
              SizedBox(width: cellWidth, child: button),
          ],
        );
      },
    );
  }
}

/// ColorOS 48 dp action with a short press and a longer release.
class ColorOsButton extends StatefulWidget {
  const ColorOsButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.tone = ColorOsButtonTone.primary,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final ColorOsButtonTone tone;

  @override
  State<ColorOsButton> createState() => _ColorOsButtonState();
}

class _ColorOsButtonState extends State<ColorOsButton> {
  bool _down = false;

  @override
  void didUpdateWidget(ColorOsButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onPressed == null) _down = false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final enabled = widget.onPressed != null;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final (background, foreground) = !enabled
        ? (colors.onSurface.withAlpha(24), theme.disabledColor)
        : switch (widget.tone) {
            ColorOsButtonTone.primary => (colors.primary, colors.onPrimary),
            ColorOsButtonTone.secondary => (
              colors.onSurface.withAlpha(
                theme.brightness == Brightness.dark ? 36 : 18,
              ),
              colors.onSurface,
            ),
            ColorOsButtonTone.destructive => (colors.error, colors.onError),
          };
    const shape = SmoothRoundedBorder.action();
    return Semantics(
      button: true,
      enabled: enabled,
      child: AnimatedScale(
        scale: _down && !reduced ? 0.96 : 1,
        duration: reduced
            ? Duration.zero
            : Duration(milliseconds: _down ? 80 : 160),
        curve: Curves.easeOutCubic,
        child: Material(
          shape: shape,
          color: background,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onHighlightChanged: !enabled || reduced
                ? null
                : (down) => setState(() => _down = down),
            customBorder: shape,
            onTap: widget.onPressed,
            focusColor: foreground.withAlpha(50),
            hoverColor: foreground.withAlpha(18),
            highlightColor: foreground.withAlpha(25),
            splashColor: Colors.transparent,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.icon != null) ...[
                      Icon(widget.icon, size: 20, color: foreground),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        widget.label,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.labelLarge?.copyWith(
                          color: foreground,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          fontFeatures: ColorOsText.counterFeatures,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
