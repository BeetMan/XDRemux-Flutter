import 'dart:math' as math;

// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../motion/reduce_motion.dart';

/// The arrow menu and overflow commands share glass, animation and safe bounds.
Future<T?> showColorOsPopup<T extends Object>({
  required BuildContext context,
  required String title,
  required List<Widget> Function(BuildContext) items,
  bool below = false,
}) {
  final overlay =
      Navigator.of(context).overlay!.context.findRenderObject() as RenderBox;
  final box = context.findRenderObject() as RenderBox;
  final anchor = MatrixUtils.transformRect(
    box.getTransformTo(overlay),
    Offset.zero & box.size,
  );
  final reduced = reduceMotionOf(context);
  final theme = Theme.of(context);
  return showGeneralDialog<T>(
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
            below,
          ),
          child: FadeTransition(
            opacity: motion,
            child: ScaleTransition(
              alignment: below ? Alignment.topRight : Alignment.centerRight,
              scale: motion.drive(Tween(begin: .86, end: 1.0)),
              child: Semantics(
                namesRoute: true,
                label: title,
                explicitChildNodes: true,
                child: IntrinsicWidth(
                  child: FrostedSurface(
                    key: below
                        ? const Key('coloros-commands')
                        : const Key('coloros-options'),
                    preset: ColorOsGlassPreset.popup,
                    radius: 24,
                    child: Material(
                      type: MaterialType.transparency,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: items(context),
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
}

class _MenuLayout extends SingleChildLayoutDelegate {
  const _MenuLayout(this.anchor, this.insets, this.fontSize, this.below);
  final Rect anchor;
  final EdgeInsets insets;
  final double fontSize;
  final bool below;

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
    final top = below
        ? (anchor.bottom + 6 + childSize.height <= bounds.bottom
              ? anchor.bottom + 6
              : anchor.top - 6 - childSize.height)
        : anchor.center.dy - childSize.height / 2;
    return Offset(
      (anchor.right + (below ? 0 : 16) - childSize.width).clamp(
        bounds.left,
        math.max(bounds.left, bounds.right - childSize.width),
      ),
      top.clamp(
        bounds.top,
        math.max(bounds.top, bounds.bottom - childSize.height),
      ),
    );
  }

  @override
  bool shouldRelayout(_MenuLayout oldDelegate) =>
      anchor != oldDelegate.anchor ||
      insets != oldDelegate.insets ||
      fontSize != oldDelegate.fontSize ||
      below != oldDelegate.below;
}
