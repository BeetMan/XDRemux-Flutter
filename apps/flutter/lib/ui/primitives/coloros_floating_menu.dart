// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../theme/coloros_theme.dart';

/// Compact action menu with native modal back, drag and dismissal behavior.
Future<T?> showColorOsFloatingMenu<T>({
  required BuildContext context,
  required List<Widget> Function(BuildContext) items,
}) => showModalBottomSheet<T>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  backgroundColor: Colors.transparent,
  elevation: 0,
  constraints: const BoxConstraints(maxWidth: 520),
  builder: (context) {
    final theme = Theme.of(context);
    final panel = SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        child: FrostedSurface(
          preset: ColorOsGlassPreset.floatingPanel,
          child: Material(
            type: MaterialType.transparency,
            child: ListTileTheme(
              data: ListTileThemeData(
                titleTextStyle: theme.textTheme.titleSmall?.copyWith(
                  color: theme.colorScheme.onSurface,
                ),
                subtitleTextStyle: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurface.withAlpha(218),
                ),
                iconColor: theme.colorScheme.primary,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(8, 10, 8, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      height: 4,
                      width: 36,
                      margin: const EdgeInsets.only(bottom: 6),
                      decoration: ShapeDecoration(
                        shape: const StadiumBorder(),
                        color: ColorOsTokens.of(theme).controls,
                      ),
                    ),
                    ...items(context),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: colorOsSystemBars(Brightness.dark),
      child: panel,
    );
  },
);
