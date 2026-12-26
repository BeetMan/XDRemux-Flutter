// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../motion/reduce_motion.dart';
import '../theme/coloros_theme.dart';

/// Labels are read-only. Actions and choices keep a 48 dp hit target.
class ColorOsChip extends StatelessWidget {
  const ColorOsChip(this.label, {super.key, this.color, this.overlay = false})
    : selected = null,
      icon = null,
      semanticsLabel = null,
      onPressed = null;

  const ColorOsChip.action(
    this.label, {
    super.key,
    required IconData this.icon,
    required this.onPressed,
    this.semanticsLabel,
  }) : color = null,
       selected = null,
       overlay = false;

  const ColorOsChip.choice(
    this.label, {
    super.key,
    required bool this.selected,
    required this.onPressed,
  }) : color = null,
       icon = null,
       semanticsLabel = null,
       overlay = false;

  final String label;
  final String? semanticsLabel;
  final IconData? icon;
  final Color? color;
  final bool overlay;
  final bool? selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final accent = highContrast
        ? scheme.primary
        : ColorOsTokens.of(theme).accent;
    final ink = color ?? scheme.onSurfaceVariant;
    if (selected == null && icon == null) {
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
    final active = selected ?? false;
    final foreground = !enabled
        ? theme.disabledColor
        : active
        ? (highContrast ? scheme.onPrimary : Colors.white)
        : scheme.onSurface;
    final text = Text(
      label,
      semanticsLabel: semanticsLabel,
      textAlign: TextAlign.center,
      style: theme.textTheme.labelLarge?.copyWith(
        color: foreground,
        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
      ),
    );
    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      child: Material(
        color: icon != null
            ? Colors.transparent
            : active
            ? (enabled ? accent : scheme.surfaceContainerHighest)
            : scheme.surfaceContainerLow,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        animationDuration: reduceMotionOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        child: InkWell(
          onTap: onPressed,
          customBorder: const StadiumBorder(),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: icon == null
                ? Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Center(widthFactor: 1, child: text),
                  )
                : Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Ink(
                      decoration: ShapeDecoration(
                        color: scheme.surface,
                        shape: const StadiumBorder(),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            icon,
                            size: 18,
                            color: enabled ? accent : foreground,
                          ),
                          const SizedBox(width: 6),
                          Flexible(child: text),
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

/// Keeps long policy names readable when a choice needs its own line.
class ColorOsChoiceGroup<T extends Enum> extends StatelessWidget {
  const ColorOsChoiceGroup({
    super.key,
    required this.values,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final List<T> values;
  final String Function(T) label;
  final T value;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final choice in values)
          ColorOsChip.choice(
            label(choice),
            key: ValueKey(choice),
            selected: choice == value,
            onPressed: onChanged == null
                ? null
                : () {
                    if (choice != value) onChanged!(choice);
                  },
          ),
      ],
    );
  }
}
