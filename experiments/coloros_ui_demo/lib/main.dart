import 'package:material_ui/material_ui.dart';

import 'demo_page.dart';
import 'ui/material/coloros_shaders.dart';
import 'ui/theme/coloros_tokens.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ColorOsShaders.instance.warmUp();
  runApp(const ColorOsDemoApp());
}

class ColorOsDemoApp extends StatefulWidget {
  const ColorOsDemoApp({super.key, this.initialDark = true});

  final bool initialDark;

  @override
  State<ColorOsDemoApp> createState() => _ColorOsDemoAppState();
}

class _ColorOsDemoAppState extends State<ColorOsDemoApp> {
  late bool _isDark = widget.initialDark;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ColorOS 17 UI Demo',
      debugShowCheckedModeBanner: false,
      theme: ColorOsTokens.buildTheme(isDark: false),
      darkTheme: ColorOsTokens.buildTheme(isDark: true),
      themeMode: _isDark ? ThemeMode.dark : ThemeMode.light,
      home: ColorOsDemoPage(
        isDark: _isDark,
        onToggleDark: () => setState(() => _isDark = !_isDark),
      ),
    );
  }
}
