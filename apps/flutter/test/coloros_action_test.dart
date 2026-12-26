// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/apple_oppo_workflow_page.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';
import 'package:xdremux/widgets/photo_conversion_options.dart';

void main() {
  testWidgets('four result actions form two pairs and stack at large text', (
    tester,
  ) async {
    final pressed = <String>[];
    const labels = ['Open', 'Share', 'Save', 'More'];
    Future<void> draw(double scale) => tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Center(
            child: SizedBox(
              width: 360,
              child: ColorOsButtonGroup(
                children: [
                  for (final name in labels)
                    ColorOsButton(
                      label: name,
                      icon: Icons.image,
                      onPressed: () => pressed.add(name),
                      tone: ColorOsButtonTone.secondary,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    Rect rect(String name) =>
        tester.getRect(find.widgetWithText(ColorOsButton, name));
    await draw(1);
    expect(rect('Open').top, rect('Share').top);
    expect(rect('More').top, rect('Save').top);
    expect(rect('More').left, rect('Share').left);
    expect(rect('Save').top - rect('Open').bottom, 8);
    await draw(2);
    for (final name in labels) {
      expect(rect(name).width, 360);
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
    }
    expect(pressed, labels);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'watermark policy stays selectable at 320 dp and double text size',
    (tester) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final previous = uiLanguage;
      setUiLanguage(AppLanguage.english);
      addTearDown(() => setUiLanguage(previous));
      await tester.pumpWidget(
        MaterialApp(
          theme: colorOsTheme(Brightness.light),
          home: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(2)),
            child: AppleOppoWorkflowPage(),
          ),
        ),
      );
      final isolate = find.byKey(const ValueKey(AppleWatermarkPolicy.isolate));
      await tester.scrollUntilVisible(
        isolate,
        360,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(isolate).right, lessThanOrEqualTo(320));
      expect(tester.getSize(isolate).height, greaterThan(48));
      await tester.tap(isolate);
      await tester.pumpAndSettle();
      expect(tester.getSemantics(isolate), isSemantics(isSelected: true));
      expect(find.text(AppleWatermarkPolicy.isolate.appHelp), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('pressed action yields to a disabled operation without firing', (
    tester,
  ) async {
    var count = 0;
    Future<void> draw(bool enabled) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ColorOsButton(
            label: '转换这张',
            onPressed: enabled ? () => count++ : null,
          ),
        ),
      ),
    );
    await draw(true);
    final button = find.byType(ColorOsButton);
    final size = tester.getSize(button);
    expect(size.height, greaterThanOrEqualTo(48));
    final finger = await tester.startGesture(tester.getCenter(button));
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pumpAndSettle();
    final press = find.descendant(
      of: button,
      matching: find.byType(AnimatedScale),
    );
    expect(tester.widget<AnimatedScale>(press).scale, 0.96);
    expect(tester.getSize(button), size);
    await draw(false);
    await finger.up();
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedScale>(press).scale, 1);
    expect(
      tester.getSemantics(button),
      isSemantics(isEnabled: false, hasTapAction: false),
    );
    expect(count, 0);
  });

  testWidgets('output choices expose selection and respect locked settings', (
    tester,
  ) async {
    final changes = <OutputTarget>[];
    Future<void> draw(bool editable) => tester.pumpWidget(
      MaterialApp(
        theme: colorOsTheme(Brightness.dark),
        home: Scaffold(
          body: PhotoOutputTargetField(
            value: OutputTarget.oppoHeic,
            enabled: editable,
            onChanged: changes.add,
          ),
        ),
      ),
    );
    await draw(true);
    final selected = find.byKey(const ValueKey(OutputTarget.oppoHeic));
    final other = find.byKey(const ValueKey(OutputTarget.hdrJpeg));
    expect(find.byType(ColorOsChip), findsNWidgets(OutputTarget.values.length));
    expect(tester.getSemantics(selected), isSemantics(isSelected: true));
    expect(
      tester.getSemantics(other),
      isSemantics(isSelected: false, hasTapAction: true),
    );
    await tester.tap(selected);
    await tester.tap(other);
    expect(changes, [OutputTarget.hdrJpeg]);
    await draw(false);
    expect(
      tester.getSemantics(other),
      isSemantics(isEnabled: false, hasTapAction: false),
    );
    await tester.tap(other, warnIfMissed: false);
    expect(changes, [OutputTarget.hdrJpeg]);
  });
}
