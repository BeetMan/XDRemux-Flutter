// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/coloros_text.dart';
import 'smooth_rounded_border.dart';

/// One ink surface for related controls, with an optional section heading.
class ColorOsGroupCard extends StatelessWidget {
  const ColorOsGroupCard({
    super.key,
    this.title,
    this.padding = const EdgeInsets.all(16),
    required this.children,
  });

  final String? title;
  final EdgeInsetsGeometry padding;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const field = OutlineInputBorder(
      borderRadius: BorderRadius.all(Radius.circular(14)),
      borderSide: BorderSide.none,
    );
    final card = Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      shape: const SmoothRoundedBorder.card(),
      clipBehavior: Clip.antiAlias,
      child: InputDecorationTheme(
        data: InputDecorationTheme.of(context).copyWith(
          filled: true,
          fillColor: theme.colorScheme.surfaceContainerLow,
          enabledBorder: field,
          disabledBorder: field,
          focusedBorder: field.copyWith(
            borderSide: BorderSide(
              color: theme.colorScheme.primary,
              width: 1.5,
            ),
          ),
        ),
        child: Padding(
          padding: padding,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ),
    );
    if (title == null) return card;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 8),
          child: Semantics(
            header: true,
            child: Text(
              ColorOsText.formatMixedText(title!),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ),
        card,
      ],
    );
  }
}
