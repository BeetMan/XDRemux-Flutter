// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../theme/coloros_theme.dart';
import 'coloros_button.dart';
import 'smooth_rounded_border.dart';

/// A two-way decision. Use `showDialog(useSafeArea: false)` so the scrim
/// also supplies the system bar appearance. The dialog insets its own content.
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
    final dialog = Dialog(
      insetPadding: const EdgeInsets.all(16),
      constraints: const BoxConstraints(maxWidth: 420),
      shape: const SmoothRoundedBorder.dialog(),
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      child: FrostedSurface(
        radius: SmoothRoundedBorder.dialogRadius,
        preset: ColorOsGlassPreset.dialog,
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
      ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: colorOsSystemBars(Brightness.dark),
      child: SafeArea(child: dialog),
    );
  }

  Widget _actions(BuildContext context) {
    final cancel = ColorOsButton(
      tone: ColorOsButtonTone.secondary,
      onPressed: () => Navigator.pop(context, false),
      label: cancelLabel,
    );
    final confirm = ColorOsButton(
      tone: destructive
          ? ColorOsButtonTone.destructive
          : ColorOsButtonTone.primary,
      onPressed: () => Navigator.pop(context, true),
      icon: confirmIcon,
      label: confirmLabel,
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
