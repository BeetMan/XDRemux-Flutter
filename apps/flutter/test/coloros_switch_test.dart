// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';

void main() {
  final knob = find.byType(ColorOsSwitch);
  final title = find.text('摄影风格 3');
  Future<void> mount(
    WidgetTester tester,
    ValueNotifier<bool> model, {
    bool enabled = true,
    bool reduced = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(Brightness.light),
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: Scaffold(
            body: ListView(
              children: [
                const SizedBox(height: 130),
                ValueListenableBuilder<bool>(
                  valueListenable: model,
                  builder: (context, value, _) => ColorOsSwitchRow(
                    title: const Text('摄影风格 3'),
                    subtitle: const Text('包含摄影风格 2'),
                    value: value,
                    onChanged: enabled ? (v) => model.value = v : null,
                  ),
                ),
                const SizedBox(height: 900),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets(
    'one switch target accepts row, thumb and drag without stealing vertical scroll',
    (tester) async {
      final model = ValueNotifier(false);
      addTearDown(model.dispose);
      await mount(tester, model);
      expect(tester.getSize(knob), const Size(44, 24));
      expect(
        tester.getSemantics(title),
        isSemantics(isToggled: false, hasTapAction: true),
      );
      await tester.tap(title);
      await tester.pump();
      expect(model.value, isTrue);
      await tester.pump(const Duration(milliseconds: 70));
      await tester.tap(knob);
      await tester.pumpAndSettle();
      expect(model.value, isFalse);
      await tester.drag(knob, const Offset(32, 0));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(title), isSemantics(isToggled: true));
      final pointer = await tester.startGesture(tester.getCenter(knob));
      await pointer.moveBy(const Offset(-34, 0));
      await pointer.cancel();
      await tester.pumpAndSettle();
      expect(model.value, isTrue);
      final y = tester.getCenter(knob).dy;
      await tester.drag(knob, const Offset(0, -64));
      await tester.pumpAndSettle();
      expect(tester.getCenter(knob).dy, lessThan(y));
      expect(model.value, isTrue);
    },
  );

  testWidgets('disabled settings expose their state and reject touch', (
    tester,
  ) async {
    final model = ValueNotifier(true);
    addTearDown(model.dispose);
    await mount(tester, model, enabled: false);
    expect(
      tester.getSemantics(title),
      isSemantics(isToggled: true, isEnabled: false, hasTapAction: false),
    );
    await tester.tap(title, warnIfMissed: false);
    await tester.drag(knob, const Offset(-36, 0), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(model.value, isTrue);
  });

  testWidgets(
    'keyboard activation follows the setting and reduced motion stops the thumb immediately',
    (tester) async {
      final model = ValueNotifier(false);
      addTearDown(model.dispose);
      await mount(tester, model, reduced: true);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(model.value, isTrue);
      final paint = tester.widget<CustomPaint>(
        find.descendant(of: knob, matching: find.byType(CustomPaint)),
      );
      int repaints = 0;
      paint.painter!.addListener(() => repaints++);
      await tester.pump(const Duration(milliseconds: 60));
      expect(repaints, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(model.value, isFalse);
    },
  );
}
