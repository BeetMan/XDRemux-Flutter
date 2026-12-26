import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/widgets/photo_conversion_options.dart';

void main() {
  int changes = 0;
  setUp(() => changes = 0);
  tearDown(() => expect(changes, 0));

  const half = Duration(milliseconds: 90);
  final editor = find.byType(PhotoConversionOptionsEditor);
  final target = find.byType(PhotoOutputTargetField);
  final styles = find.text('摄影风格 3');
  final portrait = find.text('人像模式');
  final quality = find.byType(PhotoQualitySlider);

  double height(WidgetTester tester) => tester.getSize(editor).height;

  Future<void> showEditor(
    WidgetTester tester, {
    bool jpeg = false,
    bool fixed = false,
    bool disableAnimations = false,
    bool reduceMotion = false,
  }) async {
    void record(Object _) => changes++;
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        FakeAccessibilityFeatures(reduceMotion: reduceMotion);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData.fromView(tester.view).copyWith(
            size: const Size(800, 600),
            disableAnimations: disableAnimations,
          ),
          child: Scaffold(
            body: SingleChildScrollView(
              child: PhotoConversionOptionsEditor(
                outputTarget: jpeg
                    ? OutputTarget.hdrJpeg
                    : OutputTarget.appleHeic,
                jpegQuality: 95,
                applePhotographicStyles: false,
                applePhotographicStyles3: false,
                applePortrait: false,
                gainMap444: false,
                showOutputTarget: !fixed,
                showQuality: jpeg,
                showAppleEditing: !jpeg,
                showGainMap444: !jpeg,
                onOutputTargetChanged: record,
                onQualityChanged: record,
                onStyles2Changed: record,
                onStyles3Changed: record,
                onPortraitChanged: record,
                onGainMap444Changed: record,
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets(
    'mounts at full height and only active fields remain during a resize',
    (tester) async {
      await showEditor(tester);
      final apple = height(tester);
      await tester.pumpAndSettle();
      expect(height(tester), apple);
      expect(find.byType(ColorOsSwitchRow), findsNWidgets(4));
      final styleLabel = find.bySemanticsLabel(RegExp('摄影风格 3'));
      expect(styleLabel, findsWidgets);

      await showEditor(tester, jpeg: true);
      expect(height(tester), apple);
      expect(find.byType(ColorOsSwitchRow), findsNothing);
      expect(styleLabel, findsNothing);
      expect(quality, findsOneWidget);
      await tester.pump(half);
      final mid = height(tester);
      await tester.pump(half);
      final jpeg = height(tester);
      expect(mid, inExclusiveRange(jpeg, apple));

      await showEditor(tester);
      expect(height(tester), jpeg);
      expect(quality, findsNothing);
      expect(styles, findsOneWidget);
      expect(portrait, findsOneWidget);
      await tester.pump(half);
      expect(height(tester), inExclusiveRange(jpeg, apple));
      await tester.pump(half);
      expect(height(tester), apple);
    },
  );

  testWidgets('a rapid reversal starts from the displayed height', (
    tester,
  ) async {
    await showEditor(tester);
    final apple = height(tester);
    await showEditor(tester, jpeg: true);
    await tester.pump(half);
    final interrupted = height(tester);
    await showEditor(tester);
    expect(height(tester), interrupted);
    expect(quality, findsNothing);
    expect(styles, findsOneWidget);
    await tester.pump(half);
    expect(height(tester), inExclusiveRange(interrupted, apple));
    await tester.pumpAndSettle();
    expect(height(tester), apple);
  });

  testWidgets('a fixed Live Photo mode removes only the target picker', (
    tester,
  ) async {
    await showEditor(tester);
    final shown = height(tester);
    await showEditor(tester, fixed: true);
    expect(target, findsNothing);
    expect(height(tester), shown);
    await tester.pump(half);
    final mid = height(tester);
    await tester.pump(half);
    expect(mid, inExclusiveRange(height(tester), shown));
    expect(styles, findsOneWidget);
    await showEditor(tester);
    await tester.pumpAndSettle();
    expect(height(tester), shown);
    expect(target, findsOneWidget);
  });

  for (final disable in [true, false]) {
    testWidgets(
      'one frame with ${disable ? "disableAnimations" : "reduceMotion"}',
      (tester) async {
        Future<void> show(bool jpeg) => showEditor(
          tester,
          jpeg: jpeg,
          disableAnimations: disable,
          reduceMotion: !disable,
        );
        await show(false);
        final apple = height(tester);
        await show(true);
        final jpeg = height(tester);
        expect(jpeg, lessThan(apple));
        expect(quality, findsOneWidget);
        expect(styles, findsNothing);
        await tester.pumpAndSettle();
        expect(height(tester), jpeg);
        await show(false);
        expect(height(tester), apple);
        expect(quality, findsNothing);
      },
    );
  }
}
