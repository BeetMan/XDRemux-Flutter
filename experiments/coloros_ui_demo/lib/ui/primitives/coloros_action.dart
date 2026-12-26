import 'package:flutter/widgets.dart';

import '../theme/coloros_tokens.dart';

/// Shared press, keyboard activation and focus treatment for custom controls.
class ColorOsAction extends StatefulWidget {
  const ColorOsAction({
    super.key,
    required this.onTap,
    required this.child,
    this.onLongPress,
    this.label,
    this.selected,
    this.radius = 0,
    this.highlightPress = false,
  });

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget child;
  final String? label;
  final bool? selected;
  final double radius;
  final bool highlightPress;

  @override
  State<ColorOsAction> createState() => _ColorOsActionState();
}

class _ColorOsActionState extends State<ColorOsAction> {
  bool _focused = false;
  bool _pressed = false;

  void _showFocus(bool visible) {
    setState(() => _focused = visible);
    if (visible) {
      // Keep the focused row clear of the fixed header and floating controls.
      Scrollable.ensureVisible(context, alignment: 0.5);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null || widget.onLongPress != null;
    final press = enabled && widget.highlightPress;
    final tokens = ColorOsTokens.of(context);
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      selected: widget.selected,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onShowFocusHighlight: _showFocus,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) => widget.onTap?.call(),
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          onTapDown: press ? (_) => setState(() => _pressed = true) : null,
          onTapUp: press ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: press ? () => setState(() => _pressed = false) : null,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(widget.radius),
              color: _pressed ? tokens.pressOverlay : null,
              border: _focused
                  ? Border.all(color: tokens.primary, width: 2)
                  : null,
            ),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}
