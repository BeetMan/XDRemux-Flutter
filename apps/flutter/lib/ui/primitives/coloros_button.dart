// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../motion/reduce_motion.dart';
import '../theme/coloros_text.dart';
import '../theme/coloros_theme.dart';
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
    this.busy = false,
    this.tone = ColorOsButtonTone.primary,
  });

  final String label;
  final IconData? icon;
  final bool busy;
  final VoidCallback? onPressed;
  final ColorOsButtonTone tone;

  @override
  State<ColorOsButton> createState() => _ColorOsButtonState();
}

class _ColorOsButtonState extends State<ColorOsButton> {
  // Draw the COUI midtone as a solid colour. HarmonyOS composites gradient
  // stops in the display gamut, so only the edge highlights use the shader.
  static const _highlight = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      Color(0x2BFFFFFF),
      Color(0x0CFFFFFF),
      Color(0x04FFFFFF),
      Color(0x00FFFFFF),
      Color(0x00FFFFFF),
      Color(0x04FFFFFF),
      Color(0x13FFFFFF),
      Color(0x3DFFFFFF),
    ],
    stops: [0, .04, .18, .34, .60, .75, .96, 1],
  );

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
    final reduced = reduceMotionOf(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final primary = widget.tone == ColorOsButtonTone.primary;
    final accent = ColorOsTokens.of(theme).accent;
    final midtone = Color.alphaBlend(const Color(0x19FFFFFF), accent);
    final (background, foreground) = !enabled
        ? (colors.onSurface.withAlpha(24), theme.disabledColor)
        : switch (widget.tone) {
            ColorOsButtonTone.primary =>
              highContrast
                  ? (colors.primary, colors.onPrimary)
                  : (Color(midtone.toARGB32()), Colors.white),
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
          child: Ink(
            decoration: BoxDecoration(
              gradient: primary && enabled && !highContrast ? _highlight : null,
            ),
            child: InkWell(
              onHighlightChanged: !enabled || reduced
                  ? null
                  : (down) => setState(() => _down = down),
              customBorder: shape,
              onTap: widget.onPressed,
              focusColor: foreground.withAlpha(50),
              hoverColor: foreground.withAlpha(18),
              highlightColor: primary
                  ? Colors.black.withAlpha(34)
                  : foreground.withAlpha(25),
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
                      if (widget.busy || widget.icon != null) ...[
                        if (widget.busy)
                          const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          Icon(widget.icon, size: 20, color: foreground),
                        const SizedBox(width: 6),
                      ],
                      Flexible(
                        child: Text(
                          widget.label,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: foreground,
                            fontSize: 16,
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
      ),
    );
  }
}
