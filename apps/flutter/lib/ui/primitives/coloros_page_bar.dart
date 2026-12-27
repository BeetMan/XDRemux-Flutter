// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'coloros_icon_circle.dart';

/// Shared navigation for the tools opened from the photo library.
AppBar colorOsPageBar(
  BuildContext context, {
  required String title,
  Widget? backButton,
  List<Widget>? actions,
  PreferredSizeWidget? bottom,
}) {
  final theme = Theme.of(context);
  final compact = MediaQuery.sizeOf(context).width < 600;
  return AppBar(
    toolbarHeight: compact ? kToolbarHeight : 68,
    centerTitle: compact,
    titleSpacing: 8,
    leadingWidth: 68,
    leading: backButton != null || Navigator.canPop(context)
        ? Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Center(
              child: ColorOsIconCircle(child: backButton ?? const BackButton()),
            ),
          )
        : null,
    title: Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: compact ? theme.textTheme.titleMedium : theme.textTheme.titleLarge,
    ),
    backgroundColor: theme.scaffoldBackgroundColor,
    surfaceTintColor: Colors.transparent,
    actions: actions,
    bottom: bottom,
  );
}
