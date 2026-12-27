// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/coloros_theme.dart';

/// A keyboard-focusable destination shared by the library and settings panes.
class ColorOsSidebarItem extends StatelessWidget {
  const ColorOsSidebarItem({
    super.key,
    required this.leading,
    required this.title,
    required this.selected,
    required this.onPressed,
    this.subtitle,
  });

  final Widget leading;
  final String title;
  final Widget? subtitle;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = ColorOsTokens.of(theme).accent;
    final highContrast = MediaQuery.highContrastOf(context);
    final selectedColor = highContrast ? colors.primary : accent;
    const shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.all(Radius.circular(18)),
    );
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        shape: shape,
        color: selected
            ? selectedColor.withAlpha(
                theme.brightness == Brightness.dark ? 55 : 30,
              )
            : Colors.transparent,
        child: InkWell(
          onTap: onPressed,
          customBorder: shape,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 52),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  IconTheme.merge(
                    data: IconThemeData(
                      color: selected ? selectedColor : colors.onSurfaceVariant,
                      size: 22,
                    ),
                    child: leading,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: subtitle == null ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: selected
                                ? FontWeight.w600
                                : FontWeight.w500,
                          ),
                        ),
                        if (subtitle != null) ...[
                          const SizedBox(height: 3),
                          subtitle!,
                        ],
                      ],
                    ),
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
