import 'package:flutter/widgets.dart';

// Flutter OHOS 3.41 exposes reduceMotion only on AccessibilityFeatures.
// On newer SDKs the MediaQueryData member takes precedence over this getter.
extension OhosMediaQueryMotion on MediaQueryData {
  bool get reduceMotion {
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    return dispatcher.accessibilityFeatures.reduceMotion;
  }
}

bool reduceMotionOf(BuildContext context) {
  final media = MediaQuery.of(context);
  return media.disableAnimations || media.reduceMotion;
}
