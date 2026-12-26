// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../theme/coloros_theme.dart';

class ColorOsMenuItem<T> {
  const ColorOsMenuItem(
    this.value,
    this.icon,
    this.label, {
    this.enabled = true,
  });

  final T value;
  final IconData icon;
  final String label;
  final bool enabled;
}

/// Keep pointer menus anchored in a wide window and bring phone actions
/// within thumb reach. Build the command list on demand from the current queue.
class ColorOsOverflowButton<T extends Object> extends StatelessWidget {
  const ColorOsOverflowButton({
    super.key,
    required this.tooltip,
    required this.floating,
    required this.itemBuilder,
    required this.onSelected,
  });

  final String tooltip;
  final bool floating;
  final List<ColorOsMenuItem<T>> Function() itemBuilder;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    const icon = Icon(Icons.more_vert);
    if (!floating) {
      return PopupMenuButton<T>(
        tooltip: tooltip,
        icon: icon,
        onSelected: onSelected,
        itemBuilder: (_) => [
          for (final item in itemBuilder())
            PopupMenuItem(
              value: item.value,
              enabled: item.enabled,
              child: ListTile(
                leading: Icon(item.icon),
                title: Text(item.label),
                enabled: item.enabled,
                contentPadding: EdgeInsets.zero,
              ),
            ),
        ],
      );
    }
    return IconButton(
      tooltip: tooltip,
      icon: icon,
      onPressed: () async {
        final commands = itemBuilder();
        final selected = await showColorOsFloatingMenu<T>(
          context: context,
          items: (sheet) => [
            for (final item in commands)
              ListTile(
                leading: Icon(item.icon),
                title: Text(item.label),
                enabled: item.enabled,
                onTap: item.enabled
                    ? () => Navigator.pop(sheet, item.value)
                    : null,
              ),
          ],
        );
        if (selected != null && context.mounted) onSelected(selected);
      },
    );
  }
}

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
