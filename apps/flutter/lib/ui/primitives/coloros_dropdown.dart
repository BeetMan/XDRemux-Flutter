import 'dart:math' as math;

// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../motion/reduce_motion.dart';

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
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
    final box = context.findRenderObject() as RenderBox;
    final anchor = MatrixUtils.transformRect(
      box.getTransformTo(overlay),
      Offset.zero & box.size,
    );
    final options = widget.options;
    final selected = widget.value;
    final describe = widget.description;
    final title = widget.title;
    final reduced = reduceMotionOf(context);
    final theme = Theme.of(context);
    setState(() => _open = true);
    final choice = await showGeneralDialog<T>(
      context: context,
      useRootNavigator: false,
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      barrierColor: Colors.transparent,
      transitionDuration: reduced
          ? Duration.zero
          : const Duration(milliseconds: 210),
      transitionBuilder: (_, animation, secondary, child) => child,
      pageBuilder: (context, animation, secondary) {
        final insets = MediaQuery.paddingOf(context);
        final keyboard = MediaQuery.viewInsetsOf(context);
        final motion = animation.drive(CurveTween(curve: Curves.easeOutCubic));
        return Theme(
          data: theme,
          child: CustomSingleChildLayout(
            delegate: _MenuLayout(
              anchor,
              insets.copyWith(bottom: math.max(insets.bottom, keyboard.bottom)),
              MediaQuery.textScalerOf(context).scale(16),
            ),
            child: FadeTransition(
              opacity: motion,
              child: ScaleTransition(
                alignment: Alignment.centerRight,
                scale: motion.drive(Tween(begin: .86, end: 1.0)),
                child: Semantics(
                  namesRoute: true,
                  label: title,
                  explicitChildNodes: true,
                  child: IntrinsicWidth(
                    child: FrostedSurface(
                      key: const Key('coloros-options'),
                      preset: ColorOsGlassPreset.popup,
                      radius: 24,
                      child: Material(
                        type: MaterialType.transparency,
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final option in options.entries)
                                _Option(
                                  key: ValueKey(option.key),
                                  label: option.value,
                                  description: describe?.call(option.key),
                                  selected: option.key == selected,
                                  onTap: () =>
                                      Navigator.pop(context, option.key),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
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

class _MenuLayout extends SingleChildLayoutDelegate {
  const _MenuLayout(this.anchor, this.insets, this.fontSize);
  final Rect anchor;
  final EdgeInsets insets;
  final double fontSize;

  Rect _bounds(Size size) =>
      (insets + const EdgeInsets.all(16)).deflateRect(Offset.zero & size);

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final bounds = _bounds(constraints.biggest);
    final width = math.min(
      math.max(248.0, 16 * fontSize),
      math.max(0.0, bounds.width),
    );
    return BoxConstraints(
      minWidth: math.min(168.0, width),
      maxWidth: width,
      maxHeight: math.max(0, bounds.height),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final bounds = _bounds(size);
    return Offset(
      (anchor.right + 16 - childSize.width).clamp(
        bounds.left,
        math.max(bounds.left, bounds.right - childSize.width),
      ),
      (anchor.center.dy - childSize.height / 2).clamp(
        bounds.top,
        math.max(bounds.top, bounds.bottom - childSize.height),
      ),
    );
  }

  @override
  bool shouldRelayout(_MenuLayout oldDelegate) =>
      anchor != oldDelegate.anchor ||
      insets != oldDelegate.insets ||
      fontSize != oldDelegate.fontSize;
}
