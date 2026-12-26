// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Labels on photos are read-only. Choice chips provide a full touch target
/// and publish their selection independently of the label color.
class ColorOsChip extends StatelessWidget {
  const ColorOsChip(this.label, {super.key, this.color, this.overlay = false})
    : selected = null,
      onPressed = null;

  const ColorOsChip.choice(
    this.label, {
    super.key,
    required bool this.selected,
    required this.onPressed,
  }) : color = null,
       overlay = false;

  final String label;
  final Color? color;
  final bool overlay;
  final bool? selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final ink = color ?? scheme.onSurfaceVariant;
    if (selected == null) {
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: overlay ? const Color(0xBA000000) : ink.withAlpha(23),
          shape: const StadiumBorder(),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: overlay ? 7 : 9,
            vertical: 3,
          ),
          child: Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: ink,
              fontSize: overlay ? 10 : 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
    }
    final enabled = onPressed != null;
    final active = selected!;
    return Semantics(
      button: true,
      selected: active,
      enabled: enabled,
      child: Material(
        color: active
            ? (enabled ? scheme.primary : scheme.surfaceContainerHighest)
            : scheme.surfaceContainerLow,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        animationDuration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        child: InkWell(
          onTap: onPressed,
          customBorder: const StadiumBorder(),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Center(
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: !enabled
                        ? theme.disabledColor
                        : active
                        ? scheme.onPrimary
                        : scheme.onSurface,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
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
