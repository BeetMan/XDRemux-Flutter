// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';
import 'package:xdremux/widgets/photo_conversion_options.dart';

void main() {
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
