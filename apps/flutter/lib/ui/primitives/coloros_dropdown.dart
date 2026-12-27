// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'coloros_popup.dart';

/// The setting and its current value share one tap target. The menu is
/// anchored to that row in the navigator, including inside a modal sheet.
class ColorOsDropdown<T extends Object> extends StatefulWidget {
  const ColorOsDropdown({
    super.key,
    required this.title,
    required this.value,
    required this.options,
    required this.onChanged,
    this.description,
    this.child,
  });

  final String title;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final String? Function(T)? description;
  final Widget? child;

  @override
  State<ColorOsDropdown<T>> createState() => _ColorOsDropdownState<T>();
}

class _ColorOsDropdownState<T extends Object>
    extends State<ColorOsDropdown<T>> {
  bool _open = false;

  Future<void> _show() async {
    if (_open || widget.onChanged == null) return;
    final options = widget.options;
    final selected = widget.value;
    final describe = widget.description;
    final title = widget.title;
    setState(() => _open = true);
    final choice = await showColorOsPopup<T>(
      context: context,
      title: title,
      items: (context) => [
        for (final option in options.entries)
          _Option(
            key: ValueKey(option.key),
            label: option.value,
            description: describe?.call(option.key),
            selected: option.key == selected,
            onTap: () => Navigator.pop(context, option.key),
          ),
      ],
    );
    if (!mounted) return;
    setState(() => _open = false);
    if (choice != null && widget.options.containsKey(choice)) {
      widget.onChanged?.call(choice);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = widget.onChanged != null;
    final ink = enabled ? theme.colorScheme.onSurface : theme.disabledColor;
    final muted = enabled
        ? theme.colorScheme.onSurfaceVariant
        : theme.disabledColor;
    final selected = widget.options[widget.value]!;
    final value = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            selected,
            style: theme.textTheme.bodyMedium?.copyWith(color: muted),
          ),
        ),
        const SizedBox(width: 4),
        Icon(Icons.unfold_more_rounded, size: 20, color: muted),
      ],
    );
    final title = Text(
      widget.title,
      style: theme.textTheme.titleSmall?.copyWith(color: ink),
    );
    final field = ConstrainedBox(
      constraints: const BoxConstraints(
        minWidth: double.infinity,
        minHeight: 48,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final large = MediaQuery.textScalerOf(context).scale(16) > 21;
            if (large || bounds.maxWidth < 250) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [title, const SizedBox(height: 5), value],
              );
            }
            return Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 5,
              children: [title, value],
            );
          },
        ),
      ),
    );
    return Semantics(
      button: true,
      enabled: enabled,
      expanded: _open,
      label: widget.title,
      value: selected,
      excludeSemantics: true,
      onTap: enabled ? _show : null,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: enabled ? _show : null,
          splashFactory: NoSplash.splashFactory,
          child: Ink(
            decoration: BoxDecoration(
              color: _open ? theme.colorScheme.onSurface.withAlpha(13) : null,
              borderRadius: BorderRadius.circular(14),
            ),
            child: widget.child ?? field,
          ),
        ),
      ),
    );
  }
}

class _Option extends StatelessWidget {
  const _Option({
    super.key,
    required this.label,
    required this.description,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final String? description;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      child: InkWell(
        onTap: onTap,
        autofocus: selected,
        onFocusChange: (focused) {
          if (focused && context.mounted) {
            Scrollable.ensureVisible(context, alignment: .5);
          }
        },
        splashFactory: NoSplash.splashFactory,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        label,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                      if (description != null)
                        Text(
                          description!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                SizedBox.square(
                  dimension: 24,
                  child: selected
                      ? Icon(
                          Icons.check_rounded,
                          size: 22,
                          color: theme.colorScheme.onSurface,
                        )
                      : null,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
