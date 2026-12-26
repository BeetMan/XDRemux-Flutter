import 'package:flutter/material.dart';

import '../ui/primitives/coloros_group_card.dart';
import '../ui/theme/coloros_text.dart';

/// A details group whose heading can wrap on narrow screens and at large scales.
class PhotoDetailsSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget? action;
  final List<Widget> children;

  const PhotoDetailsSection({
    super.key,
    required this.icon,
    required this.title,
    this.action,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final heading = PhotoDetailsHeading(icon: icon, title: title);
    return ColorOsGroupCard(
      padding: EdgeInsets.fromLTRB(14, action == null ? 12 : 4, 14, 12),
      children: [
        if (action == null)
          heading
        else
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                // Keep the target picker in place on the first custom edit.
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: kMinInteractiveDimension,
                  ),
                  child: heading,
                ),
                action!,
              ],
            ),
          ),
        SizedBox(height: action == null ? 8 : 4),
        ...children,
      ],
    );
  }
}

class PhotoDetailsHeading extends StatelessWidget {
  final IconData icon;
  final String title;

  const PhotoDetailsHeading({
    super.key,
    required this.icon,
    required this.title,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Flexible(
          child: Semantics(
            header: true,
            child: Text(
              ColorOsText.formatMixedText(title),
              style: theme.textTheme.titleSmall,
            ),
          ),
        ),
      ],
    );
  }
}
