import 'package:coloros_ui_demo/main.dart';
import 'package:coloros_ui_demo/ui/material.dart';
import 'package:coloros_ui_demo/ui/material/frosted_surface.dart';
import 'package:coloros_ui_demo/ui/motion/duffing_grid.dart';
import 'package:coloros_ui_demo/ui/motion/morph_overlay.dart';
import 'package:coloros_ui_demo/ui/primitives/coloros_widgets.dart';
import 'package:coloros_ui_demo/ui/theme/coloros_tokens.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void viewport(
  WidgetTester tester,
  Size size, [
  FakeViewPadding insets = const FakeViewPadding(),
]) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewPadding = insets;
  tester.view.padding = insets;
  addTearDown(tester.view.reset);
}

Finder get panel => find.descendant(
  of: find.byType(MorphOverlayHost),
  matching: find.byType(FrostedSurface),
);

Future<void> tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'floating controls fit the safe width and share the same baseline',
    (tester) async {
      viewport(tester, const Size(390, 844), const FakeViewPadding(bottom: 34));
      await tester.pumpWidget(const ColorOsDemoApp());
      final surfaces = find.descendant(
        of: find.byType(ColorOsFloatingBottomBar),
        matching: find.byType(FrostedSurface),
      );
      expect(surfaces, findsNWidgets(3));
      expect(
        tester.getRect(surfaces.first),
        const Rect.fromLTWH(16, 738, 56, 56),
      );
      expect(
        tester.getRect(surfaces.at(1)),
        const Rect.fromLTWH(109, 738, 172, 56),
      );
      expect(
        tester.getRect(surfaces.last),
        const Rect.fromLTWH(318, 738, 56, 56),
      );
      expect(tester.getSize(find.byType(AnimatedSlide)), const Size(86, 48));

      viewport(tester, const Size(320, 568), const FakeViewPadding(bottom: 48));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(surfaces.at(1)),
        const Rect.fromLTWH(84, 448, 152, 56),
      );
      expect(
        tester.getRect(surfaces.last).left -
            tester.getRect(surfaces.at(1)).right,
        12,
      );
    },
  );

  testWidgets(
    'slide previews a tab and commits once on release inside the bar',
    (tester) async {
      viewport(tester, const Size(390, 844));
      await tester.pumpWidget(const ColorOsDemoApp(initialDark: false));
      final start = tester.getCenter(find.byIcon(Icons.auto_fix_high_rounded));
      final end = tester.getCenter(find.byIcon(Icons.photo_library_rounded));
      final indicator = find.descendant(
        of: find.byType(AnimatedSlide),
        matching: find.byType(ClipPath),
      );
      final original = tester.getCenter(indicator);
      Future<TestGesture> slide() async {
        final drag = await tester.startGesture(start);
        await drag.moveTo(end);
        await tester.pumpAndSettle();
        expect(tester.getCenter(indicator).dx, closeTo(end.dx, 0.01));
        expect(find.byType(DuffingGrid), findsOneWidget);
        return drag;
      }

      final interrupted = await slide();
      await interrupted.cancel();
      await tester.pumpAndSettle();
      expect(tester.getCenter(indicator), original);
      final outside = await slide();
      await outside.moveBy(const Offset(0, -80));
      await outside.up();
      await tester.pumpAndSettle();
      expect(tester.getCenter(indicator), original);
      final commit = await slide();
      await commit.up();
      await tester.pumpAndSettle();
      expect(find.byType(DuffingGrid), findsNothing);
      expect(find.text('IMG_2401.dng'), findsOneWidget);
    },
  );

  testWidgets('switch merges row semantics and handles tap, drag and cancel', (
    tester,
  ) async {
    viewport(tester, const Size(390, 844));
    await tester.pumpWidget(const ColorOsDemoApp());
    final knob = find.byType(ColorOsSwitch).first;
    final label = find.text('无损 JPEG XL DNG');
    await Scrollable.ensureVisible(tester.element(knob), alignment: 0.5);
    await tester.pumpAndSettle();
    bool value() => tester.widget<ColorOsSwitch>(knob).value;
    expect(tester.getSize(knob), const Size(44, 24));
    expect(
      tester.getSemantics(label),
      isSemantics(isToggled: true, hasTapAction: true),
    );
    await tester.tap(label);
    await tester.pump();
    expect(value(), isFalse);
    await tester.pump(const Duration(milliseconds: 70));
    await tap(tester, knob);
    expect(value(), isTrue);
    final cancel = await tester.startGesture(tester.getCenter(knob));
    await cancel.moveBy(const Offset(-35, 0));
    await cancel.cancel();
    await tester.pumpAndSettle();
    expect(value(), isTrue);
    await tester.drag(knob, const Offset(-36, 0));
    await tester.pumpAndSettle();
    expect(value(), isFalse);
    expect(tester.getSemantics(label), isSemantics(isToggled: false));
    final y = tester.getCenter(knob).dy;
    await tester.drag(knob, const Offset(0, 64));
    await tester.pumpAndSettle();
    expect(tester.getCenter(knob).dy, greaterThan(y));
    expect(value(), isFalse);
  });

  testWidgets('edge-to-edge list and readable system icons in both themes', (
    tester,
  ) async {
    viewport(
      tester,
      const Size(390, 844),
      const FakeViewPadding(top: 54, bottom: 34),
    );
    await tester.pumpWidget(const ColorOsDemoApp(initialDark: false));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(ListView)),
      const Rect.fromLTWH(0, 0, 390, 844),
    );
    expect(
      tester.getTopLeft(find.byType(VisualBaselineTitle)).dy,
      greaterThan(54),
    );
    expect(tester.getBottomLeft(find.byType(ColorOsFloatingBottomBar)).dy, 810);
    expect(
      tester.getTopLeft(find.textContaining('已选')).dy,
      greaterThan(tester.getBottomLeft(find.byType(VisualBaselineTitle)).dy),
    );

    final light = SystemChrome.latestStyle!;
    expect(light.statusBarColor, Colors.transparent);
    expect(light.statusBarBrightness, Brightness.light);
    expect(light.statusBarIconBrightness, Brightness.dark);
    expect(light.systemNavigationBarIconBrightness, Brightness.dark);
    expect(light.systemNavigationBarColor, Colors.transparent);
    expect(light.systemNavigationBarDividerColor, Colors.transparent);
    expect(light.systemNavigationBarContrastEnforced, isFalse);
    expect(light.systemStatusBarContrastEnforced, isFalse);

    await tap(tester, find.byIcon(Icons.dark_mode_rounded));
    final dark = SystemChrome.latestStyle!;
    expect(dark.statusBarBrightness, Brightness.dark);
    expect(dark.statusBarIconBrightness, Brightness.light);
    expect(dark.systemNavigationBarIconBrightness, Brightness.light);
    await tester.fling(find.byType(ListView), const Offset(0, -360), 1000);
    await tester.pumpAndSettle();
    expect(
      tester.getBottomLeft(find.text('清空当前队列')).dy,
      lessThan(tester.getTopLeft(find.byType(ColorOsFloatingBottomBar)).dy),
    );
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets(
    'settings reflow in a cutout landscape viewport and close on back',
    (tester) async {
      viewport(
        tester,
        const Size(390, 844),
        const FakeViewPadding(top: 54, bottom: 34),
      );
      await tester.pumpWidget(const ColorOsDemoApp());
      await tap(tester, find.byIcon(Icons.tune_rounded));
      expect(tester.getBottomLeft(panel).dy, lessThan(810));

      viewport(
        tester,
        const Size(852, 340),
        const FakeViewPadding(left: 54, top: 24, right: 48, bottom: 21),
      );
      await tester.pumpAndSettle();
      expect(find.text('手机视口 (412 dp)'), findsNothing);
      expect(
        tester.getTopLeft(find.byType(VisualBaselineTitle)).dx,
        greaterThan(54),
      );
      expect(
        tester.getTopRight(find.byIcon(Icons.info_outline_rounded)).dx,
        lessThan(804),
      );
      final bounds = tester.getRect(panel);
      expect(bounds.top, greaterThan(24));
      expect(bounds.bottom, lessThan(319));
      expect(bounds.center.dx, closeTo(429, 0.01));

      expect(await tester.binding.handlePopRoute(), isTrue);
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      expect(find.text('HDR Lab'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets(
    'desktop preview keeps its open panel inside the resized window',
    (tester) async {
      viewport(tester, const Size(1120, 740));
      await tester.pumpWidget(const ColorOsDemoApp());
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('编码与预览选项')).dx,
        greaterThan(tester.getTopRight(find.byType(DuffingGrid)).dx),
      );
      expect(
        tester.getSize(find.byType(ColorOsFloatingBottomBar)).width,
        lessThanOrEqualTo(366),
      );
      await tap(tester, find.text('手机视口 (412 dp)'));
      expect(tester.getSize(find.byType(ListView)).width, closeTo(412, 2));
      await tester.tap(find.byIcon(Icons.tune_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      viewport(tester, const Size(345, 360));
      await tester.pumpAndSettle();
      expect(tester.getRect(panel).right, lessThan(345));
      expect(tester.getRect(panel).bottom, lessThan(360));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      viewport(tester, const Size(1120, 740));
      await tester.pumpAndSettle();
      await tap(tester, find.text('桌面自适应'));
      expect(tester.getSize(find.byType(ListView)).width, 1120);
    },
    variant: TargetPlatformVariant.desktop(),
  );

  testWidgets('portrait tablets use one column and reflow on rotation', (
    tester,
  ) async {
    viewport(
      tester,
      const Size(834, 1210),
      const FakeViewPadding(top: 24, bottom: 20),
    );
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.pumpAndSettle();
    final options = find.text('编码与预览选项');
    final grid = find.byType(DuffingGrid);
    expect(
      tester.getTopLeft(options).dy,
      greaterThan(tester.getBottomLeft(grid).dy),
    );
    expect(tester.getSize(grid).width, 680);
    viewport(
      tester,
      const Size(1210, 834),
      const FakeViewPadding(top: 24, bottom: 20),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(options).dx,
      greaterThan(tester.getTopRight(grid).dx),
    );
    expect(find.text('手机视口 (412 dp)'), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('keyboard can select, change tabs and dismiss a detail', (
    tester,
  ) async {
    viewport(tester, const Size(980, 700));
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.pumpAndSettle();
    Future<void> activate(Finder target, LogicalKeyboardKey key) async {
      Focus.of(tester.element(target)).requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await activate(find.text('RAW').first, LogicalKeyboardKey.space);
    expect(find.textContaining('已选 1 项'), findsOneWidget);
    await activate(find.text('结果'), LogicalKeyboardKey.enter);
    await activate(find.text('IMG_2401.dng'), LogicalKeyboardKey.enter);
    expect(panel, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets(
    'vertical grid scrolling does not select, a fast horizontal sweep fills gaps',
    (tester) async {
      viewport(tester, const Size(360, 650));
      await tester.pumpWidget(const ColorOsDemoApp());
      await tester.pumpAndSettle();
      final grid = find.byType(DuffingGrid);
      final start = tester.getTopLeft(grid);
      await tester.dragFrom(
        start + const Offset(110, 115),
        const Offset(0, -80),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('已选 2 项'), findsOneWidget);
      expect(tester.getTopLeft(grid).dy, lessThan(start.dy));
      await tester.dragFrom(
        tester.getTopLeft(grid) + const Offset(30, 125),
        const Offset(264, 0),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('已选 6 项'), findsOneWidget);
      await tester.tapAt(tester.getTopLeft(grid) + const Offset(30, 125));
      await tester.pumpAndSettle();
      expect(find.textContaining('已选 5 项'), findsOneWidget);
    },
  );

  testWidgets('progress follows vsync and only rebuilds its own controls', (
    tester,
  ) async {
    viewport(tester, const Size(390, 800));
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.pumpAndSettle();
    final title = tester.widget(find.byType(VisualBaselineTitle));
    final grid = tester.widget(find.byType(DuffingGrid));
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text('25%'), findsOneWidget);
    expect(tester.widget(find.byType(VisualBaselineTitle)), same(title));
    expect(tester.widget(find.byType(DuffingGrid)), same(grid));
    await tap(tester, find.byIcon(Icons.pause_rounded));
    await tap(tester, find.text('结果'));
    expect(find.text('025%'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text('050%'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('100%'), findsOneWidget);
    expect(find.byIcon(Icons.add_rounded), findsOneWidget);
  });

  testWidgets('cancel, drag off and confirm use the actual queue action', (
    tester,
  ) async {
    viewport(
      tester,
      const Size(320, 568),
      const FakeViewPadding(top: 28, bottom: 48),
    );
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.fling(find.byType(ListView), const Offset(0, -500), 1100);
    await tester.pumpAndSettle();
    final row = find.text('清空当前队列');
    await tap(tester, row);
    expect(tester.getBottomLeft(panel).dy, lessThan(520));
    await tester.drag(find.text('清空队列'), const Offset(-145, -90));
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    await tap(tester, find.text('取消'));
    expect(find.textContaining('已选 2 项'), findsOneWidget);
    await tap(tester, row);
    await tap(tester, find.text('清空队列'));
    expect(panel, findsNothing);
    expect(find.textContaining('已选 2 项'), findsNothing);
  });

  testWidgets(
    'reversing detail close preserves position and blocks the underlying card',
    (tester) async {
      viewport(tester, const Size(390, 844));
      await tester.pumpWidget(const ColorOsDemoApp());
      await tap(tester, find.text('结果'));
      await tap(tester, find.text('IMG_2401.dng'));
      final open = tester.getRect(panel);
      await tester.tap(find.text('收起详情'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final during = tester.getRect(panel);
      expect(during.height, lessThan(open.height));
      await tester.tapAt(during.center);
      await tester.pump();
      expect(tester.getRect(panel), during);
      await tester.pumpAndSettle();
      expect(tester.getRect(panel), open);
      await tap(tester, find.text('收起详情'));
      expect(panel, findsNothing);
    },
  );

  testWidgets(
    'a secondary mouse click or cancelled press never activates the control',
    (tester) async {
      viewport(tester, const Size(390, 844));
      await tester.pumpWidget(const ColorOsDemoApp());
      final control = find.byIcon(Icons.tune_rounded);
      await tester.tap(
        control,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryButton,
      );
      final press = await tester.startGesture(tester.getCenter(control));
      await tester.pump(const Duration(milliseconds: 65));
      await press.cancel();
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
    },
  );

  testWidgets('large type fits a compact phone and scrollable panels', (
    tester,
  ) async {
    viewport(
      tester,
      const Size(320, 568),
      const FakeViewPadding(top: 28, bottom: 48),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(const ColorOsDemoApp());
    expect(find.text('导入进度'), findsOneWidget);
    tester.platformDispatcher.textScaleFactorTestValue = 3;
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('42%')).dy,
      greaterThan(tester.getTopLeft(find.text('导入进度')).dy),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    await tester.pumpAndSettle();
    await tap(tester, find.byIcon(Icons.tune_rounded));
    expect(tester.getRect(panel).bottom, lessThan(520));
    await tap(tester, find.byIcon(Icons.close_rounded));
    await tap(tester, find.text('结果'));
    final file = find.text('IMG_2402.heic');
    await Scrollable.ensureVisible(tester.element(file), alignment: 0.4);
    await tester.pumpAndSettle();
    await tap(tester, file);
    expect(panel, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
  });

  testWidgets('reduced motion opens and dismisses a panel immediately', (
    tester,
  ) async {
    viewport(tester, const Size(390, 844));
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.tap(find.byIcon(Icons.info_outline_rounded));
    await tester.pump();
    expect(tester.getSize(panel), const Size(360, 272));
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    expect(panel, findsNothing);
  });

  testWidgets('fast tab switches preserve the scroll position of each tab', (
    tester,
  ) async {
    viewport(tester, const Size(360, 620));
    await tester.pumpWidget(const ColorOsDemoApp());
    await tester.drag(find.byType(ListView), const Offset(0, -126));
    await tester.pumpAndSettle();
    final position = tester.getTopLeft(find.byType(DuffingGrid));
    for (final tab in ['结果', '转换', '结果', '转换']) {
      await tester.tap(find.text(tab));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();
    expect(find.byType(ListView), findsOneWidget);
    expect(tester.getTopLeft(find.byType(DuffingGrid)), position);
  });

  testWidgets(
    'analytic morph samples the same position after equal wall time',
    (tester) async {
      Future<Rect> sample(int frames) async {
        final controller = SourceMorphController(vsync: tester);
        controller.snap(
          SurfaceFrame.ofRect(const Rect.fromLTWH(20, 700, 48, 48), 24, 0),
        );
        controller.animateTo(
          SurfaceFrame.ofRect(const Rect.fromLTWH(36, 180, 332, 320), 32, 1),
          open: true,
        );
        await tester.pump();
        for (int i = 0; i < frames; i++) {
          await tester.pump(Duration(microseconds: 100800 ~/ frames));
        }
        final sampled = controller.frame.value!.rect;
        controller.dispose();
        return sampled;
      }

      final reference = await sample(6);
      expect(await sample(12), reference);
      expect(await sample(14), reference);
      expect(await sample(1), reference);
    },
  );
}
