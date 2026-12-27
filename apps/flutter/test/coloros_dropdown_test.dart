// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/material/coloros_shaders.dart';
import 'package:xdremux/ui/material/frosted_surface.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';

void main() {
  final row = find.byType(ColorOsDropdown<int>);
  final popup = find.byKey(const Key('coloros-options'));
  final changes = <int>[];
  const options = {1: 'OPPO 兼容 HEIC', 2: 'Apple 标准 HEIC', 3: 'ISO HDR JPEG'};

  Future<void> open(
    WidgetTester tester, {
    Map<int, String> labels = options,
    int selected = 2,
    bool disabled = false,
    bool reduced = false,
    double scale = 1,
    Brightness brightness = Brightness.light,
  }) async {
    changes.clear();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 530);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(brightness),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.fromLTRB(6, 42, 6, 30),
            disableAnimations: reduced,
            textScaler: TextScaler.linear(scale),
          ),
          child: child!,
        ),
        home: Scaffold(
          body: SafeArea(
            child: Align(
              alignment: Alignment.bottomRight,
              child: StatefulBuilder(
                builder: (context, update) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ColorOsDropdown<int>(
                    title: '输出目标',
                    value: selected,
                    options: labels,
                    onChanged: disabled
                        ? null
                        : (v) => update(() {
                            changes.add(v);
                            selected = v;
                          }),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // Loose parent constraints must not shrink a short value's tap target.
    expect(tester.getRect(row).left, 22);
    expect(tester.getRect(row).right, 298);
    await tester.tapAt(Offset(290, tester.getCenter(row).dy));
    await tester.pumpAndSettle();
  }

  testWidgets('the checked row follows selection and dismissing never edits', (
    tester,
  ) async {
    await open(tester);
    expect(popup, findsOneWidget);
    final panel = tester.widget<FrostedSurface>(popup);
    expect(panel.radius, 24);
    expect(panel.preset, ColorOsGlassPreset.popup);
    final tick = find.byIcon(Icons.check_rounded);
    expect(tick, findsOneWidget);
    expect(
      tester.getCenter(tick).dy,
      closeTo(tester.getCenter(find.byKey(const ValueKey(2))).dy, 1),
    );
    await tester.tap(find.byKey(const ValueKey(3)));
    await tester.pumpAndSettle();
    expect(popup, findsNothing);
    expect(changes, [3]);
    expect(tester.widget<ColorOsDropdown<int>>(row).value, 3);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(tick).dy,
      closeTo(tester.getCenter(find.byKey(const ValueKey(3))).dy, 1),
    );
    await tester.tapAt(const Offset(50, 90));
    await tester.pumpAndSettle();
    expect(popup, findsNothing);
    expect(changes, [3]);
  });

  testWidgets(
    'long menus keep the selected item visible inside the system insets',
    (tester) async {
      await open(
        tester,
        selected: 11,
        scale: 2,
        brightness: Brightness.dark,
        labels: {
          for (var i = 1; i <= 12; i++) i: 'Network interface $i · Local Wi-Fi',
        },
      );
      final rect = tester.getRect(popup);
      expect(rect.left, greaterThanOrEqualTo(22));
      expect(rect.top, greaterThanOrEqualTo(58));
      expect(rect.right, lessThanOrEqualTo(298));
      expect(rect.bottom, lessThanOrEqualTo(484));
      expect(find.byKey(const ValueKey(11)).hitTestable(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(changes, isEmpty);
      expect(popup, findsNothing);
    },
  );

  testWidgets('keyboard selection, Escape, reduced motion and disabled input', (
    tester,
  ) async {
    await open(tester, reduced: true);
    expect(find.byType(BackdropFilter), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(changes, [3]);
    await tester.tap(row);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(changes, [3]);
    expect(popup, findsNothing);
    await open(tester, disabled: true);
    expect(popup, findsNothing);
    expect(changes, isEmpty);
  });
}
