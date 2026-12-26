import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/ui/material/frosted_surface.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/primitives/coloros_floating_bar.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final support = Directory.systemTemp.createTempSync('xdremux-safe-area-');
    addTearDown(() => support.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => support.path,
        );
  });

  setUpAll(() {
    ReceiveSharingIntent.setMockValues(
      initialMedia: const [],
      mediaStream: const Stream.empty(),
    );
  });

  testWidgets('system icons follow the library and sheet in both themes', (
    tester,
  ) async {
    _setView(tester, const Size(390, 844), top: 34, bottom: 24);
    final dispatcher = tester.platformDispatcher;
    addTearDown(dispatcher.clearPlatformBrightnessTestValue);
    for (final brightness in Brightness.values) {
      dispatcher.platformBrightnessTestValue = brightness;
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      final icons = brightness == Brightness.light
          ? Brightness.dark
          : Brightness.light;
      void expectBars() {
        final style = SystemChrome.latestStyle!;
        expect(style.statusBarColor, Colors.transparent);
        expect(style.statusBarIconBrightness, icons);
        expect(style.systemNavigationBarIconBrightness, icons);
        expect(style.systemNavigationBarColor, Colors.transparent);
        expect(style.systemNavigationBarContrastEnforced, isFalse);
      }

      expectBars();
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expectBars();
      final settings = find
          .ancestor(
            of: find.text('开源许可'),
            matching: find.byType(SingleChildScrollView),
          )
          .first;
      expect(tester.getBottomLeft(settings).dy, lessThanOrEqualTo(844 - 24));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'a floating menu uses light navigation icons on the dimmed library',
    (tester) async {
      _setView(tester, const Size(390, 844), top: 34, bottom: 48);
      await tester.pumpWidget(
        const XdRemuxApp(mobileGalleryPlatformOverride: true),
      );
      await tester.pumpAndSettle();
      await _dropFiles(tester, ['/nonexistent/kept.heic']);
      Brightness? icons() =>
          SystemChrome.latestStyle?.systemNavigationBarIconBrightness;
      expect(icons(), Brightness.dark);
      await tester.tap(find.byKey(const Key('library-add')));
      await tester.pumpAndSettle();
      expect(icons(), Brightness.light);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(icons(), Brightness.dark);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'the last settings group clears the gesture bar and the keyboard',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
      tester.view.padding = tester.view.viewPadding;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const XdRemuxApp());
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();

      final licenses = find.text('开源许可');
      final scroll = find
          .ancestor(of: licenses, matching: find.byType(SingleChildScrollView))
          .first;
      await tester.drag(scroll, const Offset(0, -6000));
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(licenses).dy, lessThan(844 - 34));
      expect(licenses.hitTestable(), findsOneWidget);

      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      tester.view.padding = const FakeViewPadding(top: 44);
      await tester.pumpAndSettle();
      await tester.drag(scroll, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(licenses).dy, lessThan(844 - 320));
      expect(licenses.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(find.text('默认转换设置')).dy, greaterThan(44));
    },
  );

  testWidgets('the library header counts photos and opens the defaults', (
    tester,
  ) async {
    _setView(tester, const Size(390, 844), bottom: 24);
    await tester.pumpWidget(const XdRemuxApp());
    await tester.pumpAndSettle();
    await _dropFiles(tester, ['/nonexistent/a.heic', '/nonexistent/b.jpg']);
    final count = tester.widget<Text>(find.byKey(const Key('library-count')));
    expect(count.data, '2 张照片');
    expect(count.style!.fontFeatures, [const FontFeature.tabularFigures()]);
    expect(find.byKey(const Key('batch-progress')), findsNothing);
    final add = find.byKey(const Key('library-add'));
    expect(tester.widget<FloatingActionButton>(add).onPressed, isNotNull);
    expect(
      find.descendant(of: find.byType(AppBar), matching: add),
      findsNothing,
    );
    final defaults = find.byKey(const Key('library-defaults'));
    expect(tester.widget(defaults), isA<ColorOsChip>());
    expect(tester.getSize(defaults).height, greaterThanOrEqualTo(48));
    await tester.tap(defaults);
    await tester.pumpAndSettle();
    expect(find.text('默认转换设置'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'empty import and the floating button open Photos, cancelling keeps the queue',
    (tester) async {
      _setView(tester, const Size(390, 844), top: 34, bottom: 24);
      final messenger = tester.binding.defaultBinaryMessenger;
      const photos = MethodChannel('xdremux/photo-picker');
      final calls = <String>[];
      messenger.setMockMethodCallHandler(photos, (call) async {
        calls.add(call.method);
        return [];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
      await tester.pumpWidget(
        const XdRemuxApp(mobileGalleryPlatformOverride: true),
      );
      await tester.pumpAndSettle();
      expect(find.text('从文件选择').hitTestable(), findsOneWidget);
      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();
      expect(calls, ['pickPhotos']);
      expect(find.byKey(const Key('library-add')), findsNothing);

      await _dropFiles(tester, ['/nonexistent/kept.heic']);
      final add = find.byKey(const Key('library-add'));
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(find.text('从文件选择').hitTestable(), findsOneWidget);
      expect(find.text('从相册选择').hitTestable(), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(calls, ['pickPhotos']);
      await tester.tap(add);
      await tester.pumpAndSettle();
      await tester.tap(find.text('从相册选择'));
      await tester.pumpAndSettle();
      expect(calls, ['pickPhotos', 'pickPhotos']);
      expect(find.text('kept.heic'), findsOneWidget);
      expect(find.text('全部转换（1）').hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'landscape Android keeps the add FAB clear of three-button navigation',
    (tester) async {
      const screen = Size(872, 393);
      const inset = 48.0;
      _setView(tester, screen, top: 24, right: inset);
      await tester.pumpWidget(
        const XdRemuxApp(mobileGalleryPlatformOverride: true),
      );
      await tester.pumpAndSettle();
      await _dropFiles(tester, ['/nonexistent/landscape.heic']);
      final add = find.byKey(const Key('library-add'));
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(tester.widget<FloatingActionButton>(add).onPressed, isNotNull);
      final rect = tester.getRect(add);
      expect(rect.right, lessThanOrEqualTo(screen.width - inset));
      expect(rect.bottom, greaterThan(screen.height - 40));
      expect(
        find.byKey(const Key('batch-primary')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(find.text('从相册选择').hitTestable(), findsOneWidget);
      expect(find.text('从文件选择').hitTestable(), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'five complete photo rows fit between the toolbar and the batch action',
    (tester) async {
      _setView(tester, const Size(390, 844), top: 34, bottom: 24);
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      await _dropFiles(tester, [
        for (var i = 0; i < 8; i++) '/nonexistent/photo-$i.heic',
      ]);
      final list = find.byKey(const PageStorageKey('photo-queue-list'));
      final cards = find.byType(MobileQueueCard);
      final visible = tester.getRect(list);
      final fab = tester.getRect(find.byKey(const Key('library-add')));
      expect(visible.bottom, greaterThan(fab.bottom));
      for (var i = 0; i < 5; i++) {
        final row = tester.getRect(cards.at(i));
        expect(visible.contains(row.topLeft), isTrue);
        expect(row.bottom, lessThanOrEqualTo(fab.top));
      }
      await tester.drag(list, const Offset(0, -900));
      await tester.pumpAndSettle();
      expect(find.text('photo-7.heic').hitTestable(), findsOneWidget);
      expect(
        tester.getRect(cards.last).bottom,
        lessThan(tester.getRect(find.byKey(const Key('library-add'))).top),
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('an unreadable selection stays visible above existing photos', (
    tester,
  ) async {
    _setView(tester, const Size(390, 844), top: 34, bottom: 24);
    await tester.pumpWidget(const XdRemuxApp());
    await tester.pumpAndSettle();
    await _dropFiles(tester, ['/nonexistent/queued.heic']);
    final home = tester.state<HomePageState>(find.byType(HomePage));
    await tester.runAsync(
      () => home.ingestPickedFiles([
        (name: 'missing.jpg', path: null, uri: null, readBytes: null),
      ], source: 'file_picker'),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 个无法读取'), findsOneWidget);
    expect(find.text('queued.heic'), findsOneWidget);
    expect(
      find.byKey(const Key('batch-primary')).hitTestable(),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final language in ['english', 'chinese']) {
    testWidgets('320 wide library actions stay accessible at 2x in $language', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'language': language});
      _setView(tester, const Size(320, 720), top: 40, bottom: 24);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      final importButton = find.byKey(const Key('library-import'));
      await tester.ensureVisible(importButton);
      expect(importButton.hitTestable(), findsOneWidget);
      await _dropFiles(tester, ['/nonexistent/IMG_00000000000000000001.heic']);
      for (final key in ['library-add', 'library-defaults', 'batch-primary']) {
        expect(find.byKey(Key(key)).hitTestable(), findsOneWidget, reason: key);
      }
      expect(find.byType(MobileQueueCard).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final bottomInset in [0.0, 16.0, 24.0, 48.0]) {
    testWidgets('Home buttons retain inner spacing above $bottomInset inset', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = FakeViewPadding(bottom: bottomInset);
      tester.view.viewPadding = FakeViewPadding(bottom: bottomInset);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();

      await _dropFiles(tester, ['/nonexistent/home.heic']);
      final button = find.byKey(const Key('batch-primary'));
      expect(find.text('全部转换（1）'), findsOneWidget);
      final rect = tester.getRect(button);
      final add = find.byKey(const Key('library-add'));
      expect(add.hitTestable(), findsOneWidget);
      final fab = tester.getRect(add);
      final capsule = tester.getRect(
        find.ancestor(of: button, matching: find.byType(FrostedSurface)),
      );
      expect(find.byType(ColorOsFloatingBottomBar), findsOneWidget);
      expect(fab.size, const Size.square(56));
      expect(capsule, rect.inflate(4));
      expect(capsule.height, 56);
      expect(capsule.left, 16);
      expect(fab.left - capsule.right, 12);
      expect(fab.center.dy, capsule.center.dy);
      expect(390 - fab.right, 16);
      expect(844 - fab.bottom, bottomInset + 16);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    for (final width in [320.0, 390.0]) {
      testWidgets('Details footer avoids $bottomInset inset at $width', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 844);
        tester.view.devicePixelRatio = 1;
        tester.view.padding = FakeViewPadding(bottom: bottomInset);
        tester.view.viewPadding = FakeViewPadding(bottom: bottomInset);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  return TextButton(
                    onPressed: () => showModalBottomSheet<void>(
                      context: context,
                      useSafeArea: true,
                      isScrollControlled: true,
                      builder: (context) => ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 700),
                        child: PhotoDetailsContent(
                          item: QueueItem(
                            id: 'safe-area',
                            inputPath: '/missing/photo.heic',
                            outputPath: '/missing/photo_iso.heic',
                          ),
                          details: PhotoDetailsModel(success: true),
                          fileSizeMb: '1.0',
                          isBottomSheet: true,
                        ),
                      ),
                    ),
                    child: const Text('Open details'),
                  );
                },
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open details'));
        await tester.pumpAndSettle();
        final close = find.widgetWithText(ColorOsButton, '关闭');
        final copy = find.widgetWithText(ColorOsButton, '复制全部信息');
        for (final button in [close, copy]) {
          final rect = tester.getRect(button);
          expect(844 - rect.bottom, greaterThanOrEqualTo(bottomInset + 10));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(width));
        }
        expect(tester.takeException(), isNull);
        await tester.tap(close);
        await tester.pumpAndSettle();
        expect(find.byType(PhotoDetailsContent), findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  // iPhone Duo (iOS 27.1 simulator) reports 466x678pt with the safe area on the
  // right edge (84pt, a side-mounted status/camera strip). Apple's own apps keep
  // surfaces edge-to-edge and inset only the content, so the Scaffold must stay
  // 466pt wide while the header/actions stay out of the strip.
  testWidgets('Duo side inset keeps the app bar and import inside', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1398, 2034);
    tester.view.devicePixelRatio = 3;
    tester.view.padding = FakeViewPadding(right: 252, bottom: 102);
    tester.view.viewPadding = FakeViewPadding(right: 252, bottom: 102);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const XdRemuxApp());
    await tester.pumpAndSettle();

    const usableWidth = 466.0 - 84.0;
    // Surfaces stay edge-to-edge: only the content is inset.
    final scaffold = tester.getSize(find.byType(Scaffold).first);
    expect(scaffold.width, moreOrLessEquals(466.0, epsilon: 0.5));

    final bar = tester.getRect(find.byKey(const Key('library-import')));
    expect(bar.right, greaterThan(0));
    expect(bar.right, lessThanOrEqualTo(usableWidth + 0.5));

    final iconButtons = find.byType(IconButton);
    expect(iconButtons, findsWidgets);
    final rightMost = tester.getRect(iconButtons.last);
    expect(rightMost.right, lessThanOrEqualTo(usableWidth + 0.5));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  // When the platform reports a trailing vertical bar (iOS 27
  // `UITraitCollection.verticalBarEdge`, which iPhone Duo reports as trailing),
  // the actions move into the reserved strip and the content keeps 382pt.
  testWidgets('Duo trailing vertical bar holds actions inside the strip', (
    tester,
  ) async {
    PlatformLayoutTraits.verticalBarEdge = 'trailing';
    addTearDown(() => PlatformLayoutTraits.verticalBarEdge = 'unspecified');
    tester.view.physicalSize = const Size(1398, 2034);
    tester.view.devicePixelRatio = 3;
    tester.view.padding = FakeViewPadding(right: 252, bottom: 102);
    tester.view.viewPadding = FakeViewPadding(right: 252, bottom: 102);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const XdRemuxApp());
    await tester.pumpAndSettle();

    const stripLeft = 466.0 - 84.0;
    for (final tooltip in ['添加文件', '设置']) {
      final finder = find.byTooltip(tooltip);
      expect(finder, findsOneWidget, reason: tooltip);
      final rect = tester.getRect(finder);
      expect(rect.left, greaterThanOrEqualTo(stripLeft - 0.5), reason: tooltip);
      expect(rect.right, lessThanOrEqualTo(466.0 + 0.5), reason: tooltip);
    }

    // Content still stops before the strip.
    final bar = tester.getRect(find.byKey(const Key('library-import')));
    expect(bar.right, lessThanOrEqualTo(stripLeft + 0.5));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  // Rotating the unfolded Duo can put the 84pt strip on the left. The content
  // must still avoid it, whether or not the platform reports a vertical bar,
  // and a reported bar draws its actions inside that left strip.
  for (final edge in ['trailing', 'leading', 'unspecified']) {
    testWidgets('Duo strip on the left keeps content clear (edge $edge)', (
      tester,
    ) async {
      PlatformLayoutTraits.verticalBarEdge = edge;
      addTearDown(() => PlatformLayoutTraits.verticalBarEdge = 'unspecified');
      _setView(tester, const Size(951, 669), left: 84, bottom: 21);

      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();

      final bar = tester.getRect(find.byKey(const Key('library-import')));
      expect(bar.left, greaterThanOrEqualTo(84 - 0.5));
      if (edge != 'unspecified') {
        for (final tooltip in ['添加文件', '设置']) {
          final rect = tester.getRect(find.byTooltip(tooltip));
          expect(rect.left, greaterThanOrEqualTo(0), reason: tooltip);
          expect(rect.right, lessThanOrEqualTo(84 + 0.5), reason: tooltip);
        }
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  // Without a bottom bar the floating actions are overlays on a body that runs
  // to the screen edge; they must stay above the home indicator.
  // The folded layout only drops its bottom bar once the queue reaches
  // kFloatingActionQueueThreshold, so that case queues files first.
  for (final (name, size, right, bottom, queued) in [
    ('folded, long queue', const Size(466, 678), 84.0, 34.0, 5),
    ('unfolded landscape', const Size(951, 669), 84.0, 21.0, 0),
  ]) {
    testWidgets('Duo floating actions stay above the home indicator ($name)', (
      tester,
    ) async {
      PlatformLayoutTraits.verticalBarEdge = 'trailing';
      addTearDown(() => PlatformLayoutTraits.verticalBarEdge = 'unspecified');
      _setView(tester, size, right: right, bottom: bottom);

      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      if (queued > 0) {
        await _dropFiles(tester, [
          for (var i = 0; i < queued; i++) '/nonexistent/duo-$i.heic',
        ]);
        // The floating start action only exists once the bottom bar is gone.
        expect(find.byTooltip('开始转换'), findsOneWidget);
      }

      final fabs = find.byType(FloatingActionButton);
      expect(fabs, findsWidgets);
      for (var i = 0; i < fabs.evaluate().length; i++) {
        final rect = tester.getRect(fabs.at(i));
        expect(rect.bottom, lessThanOrEqualTo(size.height - bottom + 0.5));
        // Clear of the indicator, but not lifted by a second inset.
        expect(rect.bottom, greaterThan(size.height - bottom - 40));
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('an unfolded empty library has no dormant batch action', (
    tester,
  ) async {
    _setView(tester, const Size(669, 951), bottom: 21);
    await tester.pumpWidget(const XdRemuxApp());
    await tester.pumpAndSettle();
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byKey(const Key('batch-primary')), findsNothing);
    final button = find.byKey(const Key('library-import'));
    expect(button.hitTestable(), findsOneWidget);
    expect(tester.getRect(button).bottom, lessThan(951 - 21));
  });
}

void _setView(
  WidgetTester tester,
  Size logicalSize, {
  double top = 0,
  double left = 0,
  double right = 0,
  double bottom = 0,
}) {
  const ratio = 3.0;
  tester.view.physicalSize = logicalSize * ratio;
  tester.view.devicePixelRatio = ratio;
  final padding = FakeViewPadding(
    top: top * ratio,
    left: left * ratio,
    right: right * ratio,
    bottom: bottom * ratio,
  );
  tester.view.padding = padding;
  tester.view.viewPadding = padding;
  addTearDown(tester.view.reset);
}

/// Queues files through the desktop drop channel, the same intake the host
/// window uses; the paths only need a supported extension.
Future<void> _dropFiles(WidgetTester tester, List<String> paths) async {
  final message = const StandardMethodCodec().encodeMethodCall(
    MethodCall('onFilesDropped', paths),
  );
  await tester.runAsync(() async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'xdremux/drop',
      message,
      (_) {},
    );
  });
  // Intake awaits file and FFI probes outside the fake clock.
  for (var i = 0; i < 50; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    final state = tester.state<HomePageState>(find.byType(HomePage));
    if (state.canEditQueue && state.queueItems.length == paths.length) break;
  }
  await tester.pumpAndSettle();
}
