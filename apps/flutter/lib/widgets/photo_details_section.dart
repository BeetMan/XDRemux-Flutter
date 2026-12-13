import 'package:flutter/material.dart';

/// A details group whose heading can wrap on narrow screens and at large scales.
class PhotoDetailsSection extends StatelessWidget {
  final IconData icon;
  final String title;
  final List<Widget> children;

  const PhotoDetailsSection({
    super.key,
    required this.icon,
    required this.title,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: theme.colorScheme.outlineVariant.withAlpha(100),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PhotoDetailsHeading(icon: icon, title: title),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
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
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            title,
            style: theme.textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.bold,
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      ],
    );
  }
}
