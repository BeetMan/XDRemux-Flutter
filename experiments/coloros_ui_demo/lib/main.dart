import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'demo_page.dart';
import 'ui/material.dart';
import 'ui/material/coloros_shaders.dart';
import 'ui/theme/coloros_tokens.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform.name == 'ohos') {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  await ColorOsShaders.instance.warmUp();
  runApp(const ColorOsDemoApp());
}

class ColorOsDemoApp extends StatefulWidget {
  const ColorOsDemoApp({super.key, this.initialDark});

  final bool? initialDark;

  @override
  State<ColorOsDemoApp> createState() => _ColorOsDemoAppState();
}

class _ColorOsDemoAppState extends State<ColorOsDemoApp> {
  late bool? _dark = widget.initialDark;
  final _lightTheme = ColorOsTokens.buildTheme(isDark: false);
  final _darkTheme = ColorOsTokens.buildTheme(isDark: true);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ColorOS 17 UI Demo',
      debugShowCheckedModeBanner: false,
      theme: _lightTheme,
      darkTheme: _darkTheme,
      themeMode: switch (_dark) {
        true => ThemeMode.dark,
        false => ThemeMode.light,
        null => ThemeMode.system,
      },
      home: Builder(
        builder: (context) {
          final dark = ColorOsTokens.of(context).isDark;
          final page = ColorOsDemoPage(
            isDark: dark,
            onToggleDark: () => setState(() => _dark = !(_dark ?? dark)),
          );
          final icons = dark ? Brightness.light : Brightness.dark;
          final bars = SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarBrightness: dark ? Brightness.dark : Brightness.light,
            statusBarIconBrightness: icons,
            systemStatusBarContrastEnforced: false,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
            systemNavigationBarIconBrightness: icons,
            systemNavigationBarContrastEnforced: false,
          );
          // Flutter OHOS 3.41 drops navigation fields from annotated regions.
          if (defaultTargetPlatform.name == 'ohos') {
            SystemChrome.setSystemUIOverlayStyle(bars);
            return page;
          }
          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: bars,
            child: page,
          );
        },
      ),
    );
  }
}
