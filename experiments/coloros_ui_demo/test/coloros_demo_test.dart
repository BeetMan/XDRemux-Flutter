import 'dart:math' as math;

import 'package:coloros_ui_demo/main.dart';
import 'package:coloros_ui_demo/ui/material.dart';
import 'package:coloros_ui_demo/ui/motion/spring_physics.dart';
import 'package:coloros_ui_demo/ui/primitives/smooth_shape.dart';
import 'package:coloros_ui_demo/ui/theme/coloros_tokens.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AnalyticSpringAxis', () {
    test('under-damped converges and matches numerical derivative', () {
      final axis = AnalyticSpringAxis(
        from: 0.0,
        to: 100.0,
        initialVelocity: 25.0,
        zeta: 0.65,
        omega: 20.0,
      );
      expect(axis.positionAt(0.0), closeTo(0.0, 1e-6));
      expect(axis.velocityAt(0.0), closeTo(25.0, 1e-6));
      expect(axis.positionAt(1.5), closeTo(100.0, 1e-2));
      expect(axis.velocityAt(1.5).abs(), lessThan(0.1));

      const t = 0.08;
      const eps = 1e-5;
      final numVel =
          (axis.positionAt(t + eps) - axis.positionAt(t - eps)) / (2 * eps);
      expect(axis.velocityAt(t), closeTo(numVel, 1e-2));
    });

    test('critically damped converges cleanly without overshoot', () {
      final axis = AnalyticSpringAxis(
        from: 0.0,
        to: 100.0,
        zeta: 1.0,
        omega: 20.0,
      );
      for (var t = 0.0; t <= 1.0; t += 0.02) {
        expect(axis.positionAt(t), lessThanOrEqualTo(100.0001));
      }
      expect(axis.positionAt(1.0), closeTo(100.0, 1e-3));
    });

    test('over-damped converges monotonically', () {
      final axis = AnalyticSpringAxis(
        from: 100.0,
        to: 0.0,
        zeta: 1.35,
        omega: 18.0,
      );
      var prev = axis.positionAt(0.0);
      for (var t = 0.02; t <= 1.2; t += 0.02) {
        final cur = axis.positionAt(t);
        expect(cur, lessThanOrEqualTo(prev + 1e-6));
        prev = cur;
      }
      expect(axis.positionAt(1.2), closeTo(0.0, 0.2));
    });
  });

  group('CouiTouchMotionPhysics', () {
    test('rubberBand is bounded, odd, and monotonic', () {
      const maxD = 18.0;
      const c = 0.20;
      expect(CouiTouchMotionPhysics.rubberBand(0, c, maxD), 0.0);
      final r1 = CouiTouchMotionPhysics.rubberBand(20, c, maxD);
      final r2 = CouiTouchMotionPhysics.rubberBand(120, c, maxD);
      final r3 = CouiTouchMotionPhysics.rubberBand(2000, c, maxD);
      expect(r1, greaterThan(0));
      expect(r2, greaterThan(r1));
      expect(r3, greaterThan(r2));
      expect(r3, lessThan(maxD));
      expect(
        CouiTouchMotionPhysics.rubberBand(-120, c, maxD),
        closeTo(-r2, 1e-9),
      );
    });

    test('deformScale conserves area (sx * sy == 1)', () {
      for (final (dx, dy) in const [
        (0.0, 0.0),
        (80.0, 0.0),
        (0.0, -90.0),
        (60.0, 45.0),
        (-120.0, 110.0),
      ]) {
        final (sx, sy) = CouiTouchMotionPhysics.deformScale(dx, dy, 160.0);
        expect(sx * sy, closeTo(1.0, 1e-6));
        expect(
          math.max(sx, sy),
          lessThanOrEqualTo(CouiTouchMotionPhysics.deformMaxScale + 1e-6),
        );
      }
    });
  });

  group('DuffingCellController', () {
    test('a steady hold stops ticking until the cell is released', () {
      final ctrl = DuffingCellController()
        ..begin(0, 24, 18, 0)
        ..move(0, 54, 24, 40);
      for (var t = 56.0; t < 1200; t += 16) {
        ctrl.advance(t);
      }
      expect(ctrl.hasRunningAnimations, isFalse);
      expect(ctrl.poseFor(0).lift, closeTo(1, 0.01));
      ctrl.end(1200);
      expect(ctrl.hasRunningAnimations, isTrue);
      for (var t = 1216.0; t < 2400; t += 16) {
        ctrl.advance(t);
      }
      expect(ctrl.cells, isEmpty);
    });

    test('lifts active cell, ripples across swipe, and settles to rest', () {
      final ctrl = DuffingCellController();
      ctrl.begin(0, 20, 20, 0);
      ctrl.advance(80);
      expect(ctrl.poseFor(0).lift, greaterThan(0.5));
      expect(ctrl.poseFor(0).scale, greaterThan(1.03));

      ctrl.move(1, 90, 22, 120);
      ctrl.advance(140);
      expect(ctrl.poseFor(1).zIndex, 2.0);
      expect(ctrl.poseFor(0).zIndex, 1.0);

      ctrl.end(160);
      for (var t = 176.0; t <= 1600.0; t += 16.0) {
        ctrl.advance(t);
      }
      expect(ctrl.hasRunningAnimations, isFalse);
      expect(ctrl.poseFor(0).lift, 0.0);
      expect(ctrl.poseFor(1).offsetXDp, 0.0);
    });
  });

  group('ColorOsText.formatMixedText', () {
    test(
      'inserts Han-ASCII spaces and NBSP before units, preserves CJK quotes',
      () {
        expect(ColorOsText.formatMixedText('共3项'), '共 3 项');
        expect(ColorOsText.formatMixedText('导出PNG'), '导出 PNG');
        expect(ColorOsText.formatMixedText('25.4 MB'), '25.4\u00A0MB');
        expect(
          ColorOsText.formatMixedText('共3项，25.4 MB'),
          '共 3 项，25.4\u00A0MB',
        );
        expect(ColorOsText.formatMixedText('「JXL」预览'), '「JXL」预览');
        // Idempotent
        final once = ColorOsText.formatMixedText('预计减小56.3%，节省 12.4 MB');
        expect(ColorOsText.formatMixedText(once), once);
      },
    );
  });

  group('buildSmoothRoundRectPath', () {
    test('produces exact bounds for card and horizontal stadium', () {
      const cardRect = Rect.fromLTWH(0, 0, 320, 120);
      final cardBounds = buildUniformSmoothRoundRectPath(
        cardRect,
        24,
      ).getBounds();
      expect(cardBounds.left, closeTo(0, 1e-2));
      expect(cardBounds.top, closeTo(0, 1e-2));
      expect(cardBounds.right, closeTo(320, 1e-2));
      expect(cardBounds.bottom, closeTo(120, 1e-2));

      const pillRect = Rect.fromLTWH(10, 20, 200, 48);
      final pillBounds = buildUniformSmoothRoundRectPath(
        pillRect,
        24,
      ).getBounds();
      expect(pillBounds.left, closeTo(10, 1e-2));
      expect(pillBounds.top, closeTo(20, 1e-2));
      expect(pillBounds.right, closeTo(210, 1e-2));
      expect(pillBounds.bottom, closeTo(68, 1e-2));
    });
  });

  testWidgets('ColorOsDemoApp theme, tabs, settings and rendering info', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const ColorOsDemoApp(initialDark: true));
    await tester.pumpAndSettle();

    expect(find.text('HDR Lab'), findsOneWidget);

    // Toggle Dark OLED -> Light
    await tester.tap(find.byIcon(Icons.light_mode_rounded));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.dark_mode_rounded), findsOneWidget);

    // Switch to Results tab
    await tester.tap(find.text('结果'));
    await tester.pumpAndSettle();
    expect(find.text('排版对照：比例数字 vs 等宽计数器'), findsOneWidget);

    // Open and close morphing Settings panel
    await tester.tap(find.byIcon(Icons.tune_rounded));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(find.text('悬浮毛玻璃设置面板'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pumpAndSettle();
    expect(find.text('悬浮毛玻璃设置面板'), findsNothing);

    await tester.tap(find.byIcon(Icons.info_outline_rounded));
    await tester.pumpAndSettle();
    expect(find.text('渲染后端信息'), findsOneWidget);
    expect(find.text('清空当前队列？'), findsNothing);
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pumpAndSettle();
    expect(find.text('渲染后端信息'), findsNothing);
  });
}
