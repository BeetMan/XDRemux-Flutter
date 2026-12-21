import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/widgets/queue_progress_bar.dart';

const _blue = Color(0xFF1565C0);
const _track = Color(0xFFE0E0E0);
final _roundA = DateTime.utc(2026, 12, 22, 1);
final _roundB = DateTime.utc(2026, 12, 22, 2);

({int stage, int current, int total}) _p(int stage, int current, int total) =>
    (stage: stage, current: current, total: total);

Finder get _bar => find.byType(LinearProgressIndicator);

LinearProgressIndicator _indicator(WidgetTester tester) =>
    tester.widget<LinearProgressIndicator>(_bar);

Future<void> _pumpBar(
  WidgetTester tester, {
  String itemId = 'item-a',
  DateTime? startedAt,
  ({int stage, int current, int total})? progress,
  bool reduceMotion = false,
}) async {
  tester.platformDispatcher.accessibilityFeaturesTestValue =
      FakeAccessibilityFeatures(
        disableAnimations: false,
        reduceMotion: reduceMotion,
      );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 200,
          child: QueueProgressBar(
            itemId: itemId,
            startedAt: startedAt ?? _roundA,
            progress: progress,
            color: _blue,
            backgroundColor: _track,
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('first mount snaps to the measured fraction', (tester) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 4, 10));

    final bar = _indicator(tester);
    expect(bar.value, 0.4);
    expect(bar.minHeight, 4);
    expect(bar.color, _blue);
    expect(bar.backgroundColor, _track);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('tweens measured updates and reaches the midpoint in 60ms', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 2, 10));
    await _pumpBar(tester, progress: _p(3, 6, 10));

    expect(_indicator(tester).value, 0.2);
    expect(tester.hasRunningAnimations, isTrue);

    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, closeTo(0.4, 0.001));

    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, 0.6);
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('interrupted updates tween from the current displayed value', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 0, 10));
    await _pumpBar(tester, progress: _p(3, 4, 10));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, closeTo(0.2, 0.001));

    await _pumpBar(tester, progress: _p(3, 10, 10));
    expect(_indicator(tester).value, closeTo(0.2, 0.001));

    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, closeTo(0.6, 0.001));

    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, 1.0);
  });

  testWidgets('stage changes snap instead of tweening', (tester) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(2, 1, 10));
    await _pumpBar(tester, progress: _p(3, 8, 10));

    expect(_indicator(tester).value, 0.8);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('regressions snap to the lower measured fraction', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 8, 10));
    await _pumpBar(tester, progress: _p(3, 3, 10));

    expect(_indicator(tester).value, 0.3);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('task identity and new rounds snap', (tester) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 2, 10));
    await _pumpBar(tester, progress: _p(3, 8, 10));
    await tester.pump(const Duration(milliseconds: 60));
    expect(_indicator(tester).value, closeTo(0.5, 0.001));

    await _pumpBar(tester, itemId: 'item-b', progress: _p(3, 1, 10));
    expect(_indicator(tester).value, 0.1);
    expect(tester.hasRunningAnimations, isFalse);

    await _pumpBar(tester, itemId: 'item-b', progress: _p(3, 7, 10));
    await tester.pump(const Duration(milliseconds: 40));
    await _pumpBar(
      tester,
      itemId: 'item-b',
      startedAt: _roundB,
      progress: _p(3, 9, 10),
    );
    expect(_indicator(tester).value, 0.9);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('unknown totals stay indeterminate and never invent progress', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: null);
    expect(_indicator(tester).value, isNull);

    await _pumpBar(tester, progress: _p(1, 3, 0));
    expect(_indicator(tester).value, isNull);

    await tester.pump(const Duration(seconds: 1));
    expect(_indicator(tester).value, isNull);

    await _pumpBar(tester, progress: _p(3, 5, 10));
    expect(_indicator(tester).value, 0.5);

    await _pumpBar(tester, progress: null);
    expect(_indicator(tester).value, isNull);
  });

  testWidgets(
    'reduced motion snaps known progress and freezes unknown totals',
    (tester) async {
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await _pumpBar(tester, progress: _p(3, 2, 10), reduceMotion: true);
      await _pumpBar(tester, progress: _p(3, 8, 10), reduceMotion: true);
      expect(_indicator(tester).value, 0.8);
      expect(tester.hasRunningAnimations, isFalse);

      await _pumpBar(tester, progress: null, reduceMotion: true);
      expect(_indicator(tester).value, 0.0);
      await tester.pump(const Duration(seconds: 1));
      expect(_indicator(tester).value, 0.0);
      expect(tester.hasRunningAnimations, isFalse);
    },
  );

  testWidgets('disposal stops the tween and leaves no running animation', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _pumpBar(tester, progress: _p(3, 1, 10));
    await _pumpBar(tester, progress: _p(3, 9, 10));
    await tester.pump(const Duration(milliseconds: 30));
    expect(tester.hasRunningAnimations, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
    expect(tester.hasRunningAnimations, isFalse);
    expect(_bar, findsNothing);
  });
}
