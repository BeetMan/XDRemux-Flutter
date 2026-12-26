// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../motion/elastic_surface.dart';

/// On an opaque toolbar the glass has a constant backdrop. Paint the rim
/// and shadow directly so scrolling the library needs no extra blur passes.
class ColorOsIconCircle extends StatelessWidget {
  const ColorOsIconCircle({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final solid = MediaQuery.highContrastOf(context);
    return ElasticSurface(
      child: SizedBox.square(
        dimension: 48,
        child: Stack(
          alignment: Alignment.center,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: solid
                    ? theme.colorScheme.surface
                    : dark
                    ? const Color(0xFF303030)
                    : const Color(0xFFF9F9FA),
                border: Border.all(
                  color: Colors.white.withAlpha(dark ? 35 : 220),
                  width: .8,
                ),
                boxShadow: solid
                    ? null
                    : const [
                        BoxShadow(
                          color: Color(0x14000000),
                          blurRadius: 15,
                          offset: Offset(0, 4),
                        ),
                      ],
              ),
              child: const SizedBox.square(dimension: 40),
            ),
            Material(
              type: MaterialType.transparency,
              child: IconButtonTheme(
                data: IconButtonThemeData(
                  style: IconButton.styleFrom(
                    foregroundColor: theme.colorScheme.onSurface,
                    iconSize: 22,
                    minimumSize: const Size.square(48),
                  ),
                ),
                child: child,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
