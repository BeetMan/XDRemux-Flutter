// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'smooth_rounded_border.dart';

/// A two-way decision presented with `showDialog<bool>`.
class ColorOsConfirmDialog extends StatelessWidget {
  const ColorOsConfirmDialog({
    super.key,
    required this.title,
    required this.content,
    required this.cancelLabel,
    required this.confirmLabel,
    this.confirmIcon,
    this.destructive = false,
  });

  final String title;
  final Widget content;
  final String cancelLabel;
  final String confirmLabel;
  final IconData? confirmIcon;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const inset = SmoothRoundedBorder.dialogInset;
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      constraints: const BoxConstraints(maxWidth: 420),
      shape: const SmoothRoundedBorder.dialog(),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(inset, 24, inset, inset),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (destructive) ...[
              Icon(Icons.warning_amber, color: colors.error),
              const SizedBox(height: 8),
            ],
            Semantics(
              namesRoute: true,
              header: true,
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium,
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 20),
              child: DefaultTextStyle.merge(
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
                child: content,
              ),
            ),
            _actions(context),
          ],
        ),
      ),
    );
  }

  Widget _actions(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const style = ButtonStyle(
      shape: WidgetStatePropertyAll(SmoothRoundedBorder.action()),
      minimumSize: WidgetStatePropertyAll(Size(0, 48)),
      padding: WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      ),
      visualDensity: VisualDensity.standard,
    );
    final cancel = TextButton(
      style: style.copyWith(
        foregroundColor: WidgetStatePropertyAll(colors.onSurface),
        backgroundColor: WidgetStatePropertyAll(colors.surfaceContainerHighest),
      ),
      onPressed: () => Navigator.pop(context, false),
      child: Text(cancelLabel, textAlign: TextAlign.center),
    );
    final confirm = FilledButton.icon(
      style: destructive
          ? style.copyWith(
              backgroundColor: WidgetStatePropertyAll(colors.error),
              foregroundColor: WidgetStatePropertyAll(colors.onError),
            )
          : style,
      onPressed: () => Navigator.pop(context, true),
      icon: confirmIcon == null ? null : Icon(confirmIcon, size: 18),
      label: Text(confirmLabel, textAlign: TextAlign.center),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        if (constraints.maxWidth < 280 * scale) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [cancel, const SizedBox(height: 10), confirm],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: cancel),
              const SizedBox(width: 10),
              Expanded(child: confirm),
            ],
          ),
        );
      },
    );
  }
}
