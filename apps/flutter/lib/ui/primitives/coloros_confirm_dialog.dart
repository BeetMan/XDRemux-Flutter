// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../theme/coloros_theme.dart';
import 'coloros_button.dart';
import 'smooth_rounded_border.dart';

/// The panel insets its own content. Use `showDialog(useSafeArea: false)`
/// so the scrim can also set the system bar appearance.
class ColorOsDialog extends StatelessWidget {
  const ColorOsDialog({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
    this.backgroundColor = Colors.transparent,
    this.icon,
  }) : _report = false;

  /// A scrollable report with the decision visible below the file list.
  /// [content] supplies the scroller so large lists can build rows lazily.
  const ColorOsDialog.report({
    super.key,
    required this.title,
    required this.content,
    required this.actions,
    this.backgroundColor = Colors.transparent,
  }) : icon = null,
       _report = true;

  final bool _report;
  final String title;
  final Widget content;
  final Widget actions;
  final Color backgroundColor;
  final Widget? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const inset = SmoothRoundedBorder.dialogInset;
    final panel = Material(
      type: MaterialType.transparency,
      child: LayoutBuilder(
        builder: (context, bounds) {
          const padding = EdgeInsets.fromLTRB(inset, 24, inset, inset);
          final pin =
              _report &&
              bounds.maxHeight >= 440 &&
              MediaQuery.textScalerOf(context).scale(16) <= 24;
          final body = Padding(
            padding: const EdgeInsets.fromLTRB(10, 12, 10, 20),
            child: DefaultTextStyle.merge(
              textAlign: _report ? TextAlign.start : TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
              child: content,
            ),
          );
          final column = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (icon != null) ...[icon!, const SizedBox(height: 8)],
              Semantics(
                namesRoute: true,
                header: true,
                child: Text(
                  title,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (pin)
                Flexible(child: body)
              else if (_report)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: bounds.maxHeight * .56,
                  ),
                  child: body,
                )
              else
                body,
              actions,
            ],
          );
          return pin
              ? Padding(padding: padding, child: column)
              : SingleChildScrollView(padding: padding, child: column);
        },
      ),
    );
    final dialog = Dialog(
      insetPadding: const EdgeInsets.all(16),
      constraints: BoxConstraints(maxWidth: _report ? 608 : 420),
      shape: const SmoothRoundedBorder.dialog(),
      backgroundColor: backgroundColor,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      child: backgroundColor.a == 1.0
          ? panel
          : FrostedSurface(
              radius: SmoothRoundedBorder.dialogRadius,
              preset: ColorOsGlassPreset.dialog,
              child: panel,
            ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: colorOsSystemBars(Brightness.dark),
      child: SafeArea(child: dialog),
    );
  }
}

/// A two-way decision with matched buttons for cancel and confirm.
class ColorOsConfirmDialog extends StatelessWidget {
  const ColorOsConfirmDialog({
    super.key,
    required this.title,
    required this.content,
    required this.cancelLabel,
    required this.confirmLabel,
    this.confirmIcon,
    this.confirmKey,
    this.destructive = false,
  });

  final String title;
  final Widget content;
  final String cancelLabel;
  final String confirmLabel;
  final IconData? confirmIcon;
  final Key? confirmKey;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    return ColorOsDialog(
      icon: destructive
          ? Icon(
              Icons.warning_amber,
              color: Theme.of(context).colorScheme.error,
            )
          : null,
      title: title,
      content: content,
      actions: _actions(context),
    );
  }

  Widget _actions(BuildContext context) {
    final cancel = ColorOsButton(
      tone: ColorOsButtonTone.secondary,
      onPressed: () => Navigator.pop(context, false),
      label: cancelLabel,
    );
    final confirm = ColorOsButton(
      key: confirmKey,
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
