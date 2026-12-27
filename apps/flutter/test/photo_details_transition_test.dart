import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/photo_details_service.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/primitives/coloros_sidebar_item.dart';
import 'package:xdremux/widgets/photo_details_route.dart';
import 'package:xdremux/widgets/photo_preview.dart';
import 'package:xdremux/widgets/queue_photo_labels.dart';
import 'package:xdremux/widgets/queue_photo_thumbnail.dart';
import 'package:xdremux/widgets/queue_progress_bar.dart';

final Uint8List _pngA = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);
final Uint8List _pngB = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);
final Uint8List _jpegBytes = Uint8List.fromList(<int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
  0x01,
  0x00,
  0x00,
  0x01,
  0x00,
  0x01,
  0x00,
  0x00,
  0xFF,
  0xDB,
  0x00,
  0x43,
  0x00,
  0x08,
  0x06,
  0x06,
  0x07,
  0x06,
  0x05,
  0x08,
  0x07,
  0x07,
  0x07,
  0x09,
  0x09,
  0x08,
  0x0A,
  0x0C,
  0x14,
  0x0D,
  0x0C,
  0x0B,
  0x0B,
  0x0C,
  0x19,
  0x12,
  0x13,
  0x0F,
  0x14,
  0x1D,
  0x1A,
  0x1F,
  0x1E,
  0x1D,
  0x1A,
  0x1C,
  0x1C,
  0x20,
  0x24,
  0x2E,
  0x27,
  0x20,
  0x22,
  0x2C,
  0x23,
  0x1C,
  0x1C,
  0x28,
  0x37,
  0x29,
  0x2C,
  0x30,
  0x31,
  0x34,
  0x34,
  0x34,
  0x1F,
  0x27,
  0x39,
  0x3D,
  0x38,
  0x32,
  0x3C,
  0x2E,
  0x33,
  0x34,
  0x32,
  0xFF,
  0xC0,
  0x00,
  0x0B,
  0x08,
  0x00,
  0x01,
  0x00,
  0x01,
  0x01,
  0x01,
  0x11,
  0x00,
  0xFF,
  0xC4,
  0x00,
  0x14,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x03,
  0xFF,
  0xC4,
  0x00,
  0x14,
  0x10,
  0x01,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0x00,
  0xFF,
  0xDA,
  0x00,
  0x08,
  0x01,
  0x01,
  0x00,
  0x00,
  0x3F,
  0x00,
  0x7F,
  0xFF,
  0xD9,
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Uint8List thumbnailFor(File file) =>
      file.parent.path.endsWith('${Platform.pathSeparator}b') ? _pngB : _pngA;

  setUp(() {
    CheckpointService.resetForTesting();
    PhotoDetailsService.resetForTesting();
    QueuePhotoThumbnail.cache.clear();
    XdRemuxService.thumbnailRendererForTesting = (path, _) async {
      return thumbnailFor(File(path));
    };
  });
  tearDown(() {
    PhotoDetailsService.resetForTesting();
    XdRemuxService.thumbnailRendererForTesting = null;
    QueuePhotoThumbnail.cache.clear();
    QueuePhotoThumbnail.debugForceShowToggle = false;
    setUiLanguage(AppLanguage.chinese);
  });

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 50),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  Future<Directory> makeTemp(WidgetTester tester, String prefix) async {
    return (await tester.runAsync(
      () => Directory.systemTemp.createTemp(prefix),
    ))!;
  }

  Future<File> writeJpeg(WidgetTester tester, String path) async {
    return (await tester.runAsync(() async {
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(_jpegBytes, flush: true);
      QueuePhotoThumbnail.cache[file.path] = thumbnailFor(file);
      return file;
    }))!;
  }

  Future<void> pumpApp(
    WidgetTester tester,
    Directory temp, {
    Size size = const Size(390, 844),
    double textScale = 1,
    bool disableAnimations = false,
    Map<String, Object> prefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues({
      'outputDirectory': '${temp.path}/out',
      'outputMode': 'apple',
      'outputContainer': 'heic',
      'skipExisting': false,
      ...prefs,
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        FakeAccessibilityFeatures(disableAnimations: disableAnimations);
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    await tester.pumpWidget(const XdRemuxApp());
    await pumpReal(tester, const Duration(milliseconds: 200));
    await tester.pump();
  }

  HomePageState homeState(WidgetTester tester) =>
      tester.state<HomePageState>(find.byType(HomePage));

  Future<void> dropFiles(
    WidgetTester tester,
    List<String> paths,
    int expectedCount,
  ) async {
    final drop = tester.widget<DragTarget<List<String>>>(
      find.byType(DragTarget<List<String>>),
    );
    drop.onAcceptWithDetails!(
      DragTargetDetails(data: paths, offset: Offset.zero),
    );
    final state = homeState(tester);
    for (var i = 0; i < 120; i++) {
      await pumpReal(tester);
      if (state.queueItems.length == expectedCount &&
          state.queueItems.every((item) => !item.admissionCheckInProgress)) {
        break;
      }
    }
    for (var i = 0; i < 40; i++) {
      if (tester.any(find.text('知道了'))) {
        await tester.tap(find.text('知道了'));
        await tester.pump();
      }
      await pumpReal(tester);
      if (homeState(tester).queueIntakeCount == 0) break;
    }
    await tester.pump();
    expect(state.queueItems, hasLength(expectedCount));
  }

  Future<List<QueueItem>> seedQueue(
    WidgetTester tester,
    Directory temp, {
    int count = 3,
    Size size = const Size(390, 844),
    double textScale = 1,
    bool disableAnimations = false,
    Map<String, Object> prefs = const {},
    List<String>? names,
  }) async {
    final files = <String>[];
    for (var i = 0; i < count; i++) {
      final name = names?[i] ?? 'photo-$i.jpg';
      final file = await writeJpeg(tester, '${temp.path}/in/$name');
      files.add(file.path);
    }
    await pumpApp(
      tester,
      temp,
      size: size,
      textScale: textScale,
      disableAnimations: disableAnimations,
      prefs: prefs,
    );
    await dropFiles(tester, files, count);
    return homeState(tester).queueItems;
  }

  File motionSample() {
    final candidates = [
      File('integration_test/assets/motion1.jpg'),
      File('apps/flutter/integration_test/assets/motion1.jpg'),
    ];
    return candidates.firstWhere(
      (file) => file.existsSync(),
      orElse: () => candidates.first,
    );
  }

  Finder card(QueueItem item) => find.byKey(photoDetailsCardKey(item.id));
  Finder cardImage(QueueItem item) => find.descendant(
    of: card(item),
    matching: find.byType(QueuePhotoThumbnail),
  );

  BoxDecoration cardDecoration(WidgetTester tester, QueueItem item) {
    final box = tester.widget<DecoratedBox>(
      find.ancestor(of: card(item), matching: find.byType(DecoratedBox)).first,
    );
    return box.decoration as BoxDecoration;
  }

  Future<void> openCard(
    WidgetTester tester,
    QueueItem item, {
    bool settle = true,
  }) async {
    final name = find.descendant(
      of: card(item),
      matching: find.text(item.fileName),
    );
    await tester.ensureVisible(name.last);
    await tester.tap(name.last);
    await tester.pump();
    if (settle) {
      await tester.pump(const Duration(milliseconds: 320));
      await tester.pump();
    }
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
    expect(
      tester
          .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
          .itemId,
      item.id,
    );
  }

  Future<void> closeDetails(WidgetTester tester, {bool settle = true}) async {
    if (settle) {
      await tester.pump(const Duration(milliseconds: 320));
      await tester.tap(
        find
            .descendant(
              of: find.byType(PhotoDetailsSession),
              matching: find.byKey(const Key('photo-details-close')),
            )
            .first,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
    } else {
      await tester.binding.handlePopRoute();
      await tester.pump();
    }
  }

  Rect? flightRect(WidgetTester tester) {
    final finder = find.byKey(photoDetailsFlightKey);
    if (!tester.any(finder)) return null;
    return tester.getRect(finder);
  }

  double detailsOpacity(WidgetTester tester) {
    var opacity = 1.0;
    tester.element(find.byType(PhotoDetailsSession)).visitAncestorElements((
      element,
    ) {
      final widget = element.widget;
      if (widget is Opacity) opacity *= widget.opacity;
      return true;
    });
    return opacity;
  }

  bool rectClose(Rect a, Rect b, {double epsilon = 3}) {
    return (a.left - b.left).abs() <= epsilon &&
        (a.top - b.top).abs() <= epsilon &&
        (a.width - b.width).abs() <= epsilon &&
        (a.height - b.height).abs() <= epsilon;
  }

  testWidgets(
    'non-first card expands from its image and returns to the same scroll offset',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-flight-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 8);
      final target = items[4];
      await tester.scrollUntilVisible(card(target), 80);
      // Start below the preview so this exercises upward travel at any row height.
      await Scrollable.ensureVisible(
        tester.element(card(target)),
        alignment: 0.75,
      );
      await tester.pump();
      final scrollable = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      final offsetBefore = scrollable.position.pixels;
      final sourceImage = tester.getRect(cardImage(target));
      final sourceCard = tester.getRect(card(target));

      await tester.tap(card(target));
      await tester.pump();
      expect(find.byKey(photoDetailsScrimKey), findsOneWidget);
      final startFlight = flightRect(tester);
      expect(startFlight, isNotNull);
      expect(rectClose(startFlight!, sourceImage, epsilon: 8), isTrue);

      await tester.pump(const Duration(milliseconds: 150));
      final midFlight = flightRect(tester);
      expect(midFlight, isNotNull);
      expect(midFlight!.width, greaterThan(startFlight.width + 4));
      expect(midFlight.top, lessThan(startFlight.top - 4));

      await tester.pump(const Duration(milliseconds: 180));
      await tester.pump();
      final preview = tester.getRect(
        find.byKey(photoDetailsPreviewFrameKey).evaluate().isEmpty
            ? find.byType(QueuePhotoThumbnail).last
            : find.byKey(photoDetailsPreviewFrameKey),
      );
      final surface = tester.getRect(
        find.byKey(const Key('photo-details-surface')),
      );
      expect(surface.width, greaterThan(sourceCard.width));
      final endFlight = flightRect(tester);
      if (endFlight != null) {
        expect(rectClose(endFlight, preview, epsilon: 12), isTrue);
      } else {
        expect(
          tester.getRect(find.byType(QueuePhotoThumbnail).last).width,
          closeTo(preview.width, 12),
        );
      }

      await tester.tap(
        find
            .descendant(
              of: find.byType(PhotoDetailsSession),
              matching: find.byKey(const Key('photo-details-close')),
            )
            .first,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final reverseFlight = flightRect(tester);
      expect(reverseFlight, isNotNull);
      expect(reverseFlight!.width, lessThan(preview.width - 4));

      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
      expect(scrollable.position.pixels, closeTo(offsetBefore, 1));
      expect(tester.getRect(cardImage(target)), sourceImage);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'same-name photos keep session isolation when an older inspect returns last',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-isolate-');
      addTearDown(() => temp.delete(recursive: true));
      final a = await writeJpeg(tester, '${temp.path}/a/same.jpg');
      final b = await writeJpeg(tester, '${temp.path}/b/same.jpg');

      await pumpApp(tester, temp, size: const Size(1024, 800));
      await dropFiles(tester, [a.path, b.path], 2);
      final items = homeState(tester).queueItems;
      expect(items, hasLength(2));
      expect(items[0].id, isNot(items[1].id));
      expect(items[0].fileName, 'same.jpg');
      expect(items[1].fileName, 'same.jpg');
      final itemA = items[0];
      final itemB = items[1];
      final gates = <String, Completer<void>>{
        itemA.inputPath: Completer<void>(),
        itemB.inputPath: Completer<void>(),
      };
      PhotoDetailsService.loadOverrideForTesting = (path) async {
        await gates[path]!.future;
        return PhotoDetailsSnapshot(
          details: PhotoDetailsModel(
            success: true,
            model: path == itemA.inputPath ? 'CAM-A' : 'CAM-B',
          ),
          fileSizeMb: path == itemA.inputPath ? '1.11' : '2.22',
          fileExists: true,
        );
      };

      await tester.tap(card(itemA));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        itemA.id,
      );
      await closeDetails(tester);
      expect(find.byType(PhotoDetailsSession), findsNothing);

      await tester.tap(card(itemB));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        itemB.id,
      );
      gates[itemB.inputPath]!.complete();
      await tester.pump();
      await pumpReal(tester);
      await tester.pump(const Duration(milliseconds: 50));
      // The metadata panel can be beyond the list's initial cache extent.
      await tester.scrollUntilVisible(
        find.text('CAM-B'),
        160,
        scrollable: find
            .ancestor(of: find.text('转换选项'), matching: find.byType(Scrollable))
            .first,
      );
      expect(find.text('CAM-B'), findsWidgets);

      gates[itemA.inputPath]!.complete();
      await tester.pump();
      await pumpReal(tester);
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        itemB.id,
      );
      expect(find.text('CAM-B', skipOffstage: false), findsWidgets);
      expect(find.text('CAM-A', skipOffstage: false), findsNothing);
      expect(find.textContaining(itemB.inputPath), findsWidgets);
      await closeDetails(tester);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'rapid taps open one session and reverse close ignores the next card',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-rapid-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 3);
      await tester.tap(card(items[1]));
      await tester.tap(card(items[1]), warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.byType(PhotoDetailsSession), findsOneWidget);

      await closeDetails(tester);
      expect(find.byType(PhotoDetailsSession), findsNothing);
      await openCard(tester, items[1]);
      await closeDetails(tester, settle: false);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(card(items[2]), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);

      await openCard(tester, items[2]);
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        items[2].id,
      );
      await closeDetails(tester);
    },
  );

  testWidgets(
    'removing the source card closes details without leftover chrome',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-remove-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 2);
      await openCard(tester, items.first);
      homeState(tester).removeQueueItem(items.first.id);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
      expect(find.byKey(photoDetailsScrimKey), findsNothing);
      expect(find.byKey(photoDetailsFlightKey), findsNothing);
    },
  );

  testWidgets(
    'desktop details button and output menu share the card origin path',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-menu-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 2,
        size: const Size(1024, 800),
      );
      await tester.tap(find.byTooltip('照片详情').first);
      await tester.pump();
      expect(find.byKey(photoDetailsScrimKey), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      await closeDetails(tester);

      final item = items.first;
      final output = await writeJpeg(tester, item.outputPath);
      item.status = QueueItemStatus.converted;
      item.publishedOutputPaths
        ..clear()
        ..add(output.path);
      tester.element(find.byType(HomePage)).markNeedsBuild();
      await tester.pump();
      expect(find.byTooltip('照片详情'), findsWidgets);
      await tester.tap(find.byTooltip('照片详情').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        item.id,
      );
      await closeDetails(tester);
    },
  );

  testWidgets('converted card takeoff can crossfade to the original preview', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-crossfade-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 1,
      size: const Size(1024, 800),
    );
    final item = items.single;
    final output = await writeJpeg(tester, '${temp.path}/out/photo-0.jpg');
    QueuePhotoThumbnail.cache[item.inputPath] = _pngA;
    QueuePhotoThumbnail.cache[output.path] = _pngB;
    item.outputPath = output.path;
    item.status = QueueItemStatus.converted;
    tester.element(find.byType(HomePage)).markNeedsBuild();
    await tester.pump();
    await tester.pump();
    final thumb = tester.state<QueuePhotoThumbnailState>(
      find.descendant(
        of: card(item),
        matching: find.byType(QueuePhotoThumbnail),
      ),
    );
    expect(thumb.displayPath, output.path);
    expect(thumb.visibleBytes, _pngB);
    await openCard(tester, item, settle: false);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(photoDetailsFlightKey), findsOneWidget);
    final flightImages = tester
        .widgetList<Image>(
          find.descendant(
            of: find.byKey(photoDetailsFlightKey),
            matching: find.byType(Image),
          ),
        )
        .map((image) => (image.image as MemoryImage).bytes)
        .toList();
    expect(flightImages, contains(_pngB));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
    await closeDetails(tester);
    final cardImage = tester.widget<Image>(
      find.descendant(of: card(item), matching: find.byType(Image)).first,
    );
    expect((cardImage.image as MemoryImage).bytes, _pngB);
  });

  testWidgets(
    'delayed metadata still shows the first transition frame and can close early',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-delay-');
      addTearDown(() => temp.delete(recursive: true));
      PhotoDetailsService.debugLoadDelay = const Duration(seconds: 1);
      PhotoDetailsService.loadOverrideForTesting = (path) async {
        return PhotoDetailsSnapshot(
          details: PhotoDetailsModel(success: true, model: 'DELAYED'),
          fileSizeMb: '0.01',
          fileExists: true,
        );
      };
      final items = await seedQueue(tester, temp, count: 2);
      await tester.tap(find.text(items.first.fileName).last);
      await tester.pump();
      expect(find.byKey(photoDetailsScrimKey), findsOneWidget);
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      expect(
        find.byKey(const Key('photo-details-metadata-pending')),
        findsOneWidget,
      );
      await tester.pump(const Duration(milliseconds: 160));
      await closeDetails(tester, settle: false);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'thumbnail failure uses a same-size placeholder and still opens',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-thumb-');
      addTearDown(() => temp.delete(recursive: true));
      XdRemuxService.thumbnailRendererForTesting = (path, _) async => null;
      QueuePhotoThumbnail.cache.clear();
      final items = await seedQueue(tester, temp, count: 1);
      QueuePhotoThumbnail.cache.clear();
      await openCard(tester, items.single);
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      expect(find.byIcon(Icons.photo), findsWidgets);
      await closeDetails(tester);
    },
  );

  for (final count in [1, 10]) {
    testWidgets(
      'reopening details re-reads a repaired output directory ($count items)',
      (tester) async {
        final temp = await makeTemp(tester, 'xdremux-b5-repair-');
        addTearDown(() => temp.delete(recursive: true));
        final obstacle = File('${temp.path}/out')..writeAsStringSync('blocked');
        final items = await seedQueue(
          tester,
          temp,
          count: count,
          prefs: {'outputDirectory': obstacle.path},
        );
        Future<void> waitForRefresh() async {
          final state = homeState(tester);
          for (var i = 0; i < 60 && state.photoPlanRefreshInProgress; i++) {
            await pumpReal(tester);
          }
          expect(state.photoPlanRefreshInProgress, isFalse);
          await tester.pump();
        }

        final id = items.first.id;
        await openCard(tester, items.first);
        await waitForRefresh();
        expect(
          homeState(
            tester,
          ).photoExecutionPlanForItem(id)!.blockers.map((b) => b.kind.name),
          contains('outputParentIsFile'),
        );
        await closeDetails(tester);
        await tester.runAsync(() async {
          await obstacle.delete();
          await Directory(obstacle.path).create();
        });
        await openCard(tester, homeState(tester).queueItems.first);
        await waitForRefresh();
        expect(
          homeState(
            tester,
          ).photoExecutionPlanForItem(id)!.blockers.map((b) => b.kind.name),
          isNot(contains('outputParentIsFile')),
        );
        await closeDetails(tester);
      },
    );
  }

  testWidgets('closing details does not cancel a running conversion', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-running-');
    addTearDown(() => temp.delete(recursive: true));
    final sample = motionSample();
    expect(sample.existsSync(), isTrue);
    final input = await tester.runAsync(() async {
      final dest = File('${temp.path}/in/motion1.jpg');
      await dest.parent.create(recursive: true);
      await dest.writeAsBytes(await sample.readAsBytes(), flush: true);
      return dest;
    });
    QueuePhotoThumbnail.cache[input!.path] = _pngA;
    await pumpApp(tester, temp);
    final other = await writeJpeg(tester, '${temp.path}/in/still.jpg');
    await dropFiles(tester, [input.path, other.path], 2);
    final item = homeState(tester).queueItems.first;
    final sibling = homeState(tester).queueItems.last;
    await openCard(tester, item);
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('转换这张'), findsOneWidget);
    await tester.tap(find.text('转换这张'));
    await tester.pump();
    final confirm = find.byKey(const Key('preflight-dialog'));
    if (tester.any(confirm)) {
      await tester.tap(
        find.descendant(of: confirm, matching: find.byKey(const Key('preflight-confirm'))),
      );
      await tester.pump();
    }
    await pumpReal(tester, const Duration(milliseconds: 80));
    expect(
      homeState(tester).isProcessing || item.status == QueueItemStatus.running,
      isTrue,
    );
    expect(find.byKey(const Key('batch-progress')), findsOneWidget);
    expect(find.text('0/1'), findsOneWidget);
    expect(find.text('取消转换'), findsWidgets);
    // One real timer tick updates the running card, not the entire list.
    final idle = find.descendant(
      of: card(sibling),
      matching: find.byType(MobileQueueCard),
    );
    final idleWidget = tester.widget<MobileQueueCard>(idle);
    await tester.pump(const Duration(milliseconds: 160));
    expect(item.status, QueueItemStatus.running);
    final bar = tester.widget<QueueProgressBar>(
      find.descendant(of: card(item), matching: find.byType(QueueProgressBar)),
    );
    expect(bar.itemId, item.id);
    expect(bar.progress, isNotNull);
    expect(bar.progress, item.progress);
    expect(tester.widget<MobileQueueCard>(idle), same(idleWidget));
    await closeDetails(tester, settle: false);
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      homeState(tester).isProcessing || item.status == QueueItemStatus.running,
      isTrue,
    );
    await openCard(tester, item);
    expect(item.status, QueueItemStatus.running);
    await closeDetails(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('overwrite confirmation cancel leaves the queue unchanged', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-overwrite-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(tester, temp, count: 1);
    final item = items.single;
    await tester.runAsync(() async {
      final planned = homeState(tester).queueItems.single.outputPath;
      await Directory(File(planned).parent.path).create(recursive: true);
      File(planned).writeAsBytesSync(_jpegBytes);
    });
    await openCard(tester, item);
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('转换这张'), findsOneWidget);
    final statusBefore = homeState(tester).queueItems.single.status;
    await tester.tap(find.text('转换这张'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('取消'), findsWidgets);
    await tester.tap(find.text('取消').last);
    await tester.pump();
    expect(homeState(tester).isProcessing, isFalse);
    expect(homeState(tester).queueItems.single.status, statusBefore);
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
    await closeDetails(tester);
  });

  testWidgets('390 and 1024 layouts keep a stable preview and close with Esc', (
    tester,
  ) async {
    for (final size in [const Size(390, 844), const Size(1024, 800)]) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final temp = await makeTemp(tester, 'xdremux-b5-size-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 2, size: size);
      await openCard(tester, items.last);
      expect(find.byKey(const Key('photo-details-surface')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
    }
  });

  testWidgets('resizing across 639 and 640 keeps details closable', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-resize-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 2,
      size: const Size(639, 800),
    );
    await openCard(tester, items.first);
    tester.view.physicalSize = const Size(640, 800);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(639, 800);
    await tester.pump();
    await closeDetails(tester);
    expect(find.byType(PhotoDetailsSession), findsNothing);
  });

  testWidgets('B3 narrow large-font locales still open from a card', (
    tester,
  ) async {
    for (final lang in AppLanguage.values) {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      setUiLanguage(lang);
      final temp = await makeTemp(tester, 'xdremux-b5-b3-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 1,
        size: const Size(320, 640),
        textScale: 2,
      );
      await openCard(tester, items.single);
      expect(find.byKey(const Key('photo-details-surface')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await closeDetails(tester);
    }
  });

  testWidgets(
    'reduced motion opens immediately and system back restores focus',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-motion-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 2,
        disableAnimations: true,
      );
      await tester.tap(find.text(items.first.fileName).last);
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      expect(find.byKey(photoDetailsFlightKey), findsNothing);
      final preview = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(QueuePhotoThumbnail),
      );
      expect(preview, findsOneWidget);
      final previewOpacity = tester.widget<Opacity>(
        find.ancestor(of: preview, matching: find.byType(Opacity)).first,
      );
      expect(previewOpacity.opacity, 1);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
      await tester.pump();
      final cardFocus = tester.widget<Focus>(
        find
            .ancestor(
              of: find.text(items.first.fileName).last,
              matching: find.byType(Focus),
            )
            .first,
      );
      expect(
        cardFocus.focusNode?.hasFocus == true ||
            find
                .ancestor(
                  of: find.text(items.first.fileName).last,
                  matching: find.byType(Focus),
                )
                .evaluate()
                .any((element) {
                  final widget = element.widget as Focus;
                  return widget.focusNode?.hasFocus == true;
                }),
        isTrue,
      );
      final row = cardDecoration(tester, items.first);
      expect(row.border, isNull);
      expect(
        row.borderRadius,
        const BorderRadius.vertical(top: Radius.circular(22)),
      );
    },
  );

  testWidgets(
    'details edits keep action counts and closing does not rewrite options',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-actions-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 2,
        size: const Size(1024, 800),
      );
      final item = items.first;
      await openCard(tester, item);
      await pumpReal(tester);
      final beforeCustom = item.hasCustomPhotoSettings;
      expect(beforeCustom, isFalse);
      final choices = find.byKey(const Key('photo-output-targets'));
      final dropdown = find.byType(ColorOsDropdown<OutputTarget>);
      expect(tester.any(choices) || tester.any(dropdown), isTrue);
      if (tester.any(choices)) {
        await tester.tap(find.text('ISO HDR JPEG').first);
        await tester.pump();
      } else {
        await tester.tap(dropdown.first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('ISO HDR JPEG'), findsWidgets);
        await tester.tap(find.text('ISO HDR JPEG').last);
        await tester.pump();
      }
      expect(item.hasCustomPhotoSettings, isTrue);
      expect(item.photoOptions?.outputTarget, OutputTarget.hdrJpeg);
      final reset = find.text('恢复默认');
      expect(reset, findsOneWidget);
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await tester.pump();
      expect(item.hasCustomPhotoSettings, isFalse);
      await closeDetails(tester);
      expect(item.hasCustomPhotoSettings, isFalse);

      await tester.tap(find.byTooltip('移出队列').last);
      await tester.pump();
      expect(homeState(tester).queueItems, hasLength(1));
    },
  );

  testWidgets('SDR JPEG refusal clears when the photo returns to HEIC', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-jpeg-target-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(tester, temp, count: 2);
    final state = homeState(tester);
    final item = items.first;
    Future<void> waitForPlan() async {
      for (var i = 0; i < 100 && item.admissionCheckInProgress; i++) {
        await pumpReal(tester);
      }
      expect(item.admissionCheckInProgress, isFalse);
      await tester.pump();
    }

    expect(
      state.updatePhotoOptionsForItem(
        item.id,
        (options) => options.copyWith(outputTarget: OutputTarget.hdrJpeg),
      ),
      isTrue,
    );
    await waitForPlan();
    expect(
      item.admissionIssue?.kind,
      PhotoAdmissionIssueKind.requestUnsupported,
    );
    expect(item.admissionIssue?.message, contains('带 HDR 增益图的 HEIC 原片'));
    expect(state.photoExecutionPlanForItem(item.id)!.executable, isFalse);
    expect(items.last.status, QueueItemStatus.pending);
    expect(state.resetPhotoSettingsForItem(item.id), isTrue);
    await waitForPlan();
    expect(item.admissionIssue, isNull);
    expect(item.status, QueueItemStatus.pending);
    expect(state.photoExecutionPlanForItem(item.id)!.executable, isTrue);
  });

  testWidgets(
    'invisible details controls cannot convert or close mid-transition',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-invisible-');
      addTearDown(() => temp.delete(recursive: true));
      final sample = motionSample();
      expect(sample.existsSync(), isTrue);
      final input = await tester.runAsync(() async {
        final dest = File('${temp.path}/in/motion1.jpg');
        await dest.parent.create(recursive: true);
        await dest.writeAsBytes(await sample.readAsBytes(), flush: true);
        return dest;
      });
      QueuePhotoThumbnail.cache[input!.path] = _pngA;
      await pumpApp(tester, temp);
      await dropFiles(tester, [input.path], 1);
      final item = homeState(tester).queueItems.single;
      await tester.tap(card(item));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      final convert = find.text('转换这张');
      expect(convert, findsOneWidget);
      await tester.tap(convert, warnIfMissed: false);
      await tester.pump();
      expect(item.status, QueueItemStatus.pending);
      expect(homeState(tester).isProcessing, isFalse);
      expect(find.byKey(const Key('preflight-dialog')), findsNothing);
      final close = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byKey(const Key('photo-details-close')),
      );
      await tester.tap(close.first, warnIfMissed: false);
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 320));
      await tester.tap(find.text('转换这张'));
      await tester.pump();
      final confirm = find.byKey(const Key('preflight-dialog'));
      if (tester.any(confirm)) {
        await tester.tap(find.text('取消').last);
        await tester.pump();
        expect(item.status, QueueItemStatus.pending);
      } else {
        expect(
          homeState(tester).isProcessing ||
              item.status != QueueItemStatus.pending,
          isTrue,
        );
      }
      await closeDetails(tester);
    },
  );

  testWidgets('reverse starts from the current flight geometry', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-reverse-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(tester, temp, count: 2);
    await tester.tap(card(items.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final before = flightRect(tester);
    expect(before, isNotNull);
    await tester.binding.handlePopRoute();
    await tester.pump();
    final after = flightRect(tester);
    expect(after, isNotNull);
    expect((after!.width - before!.width).abs(), lessThanOrEqualTo(5));
    expect((after.height - before.height).abs(), lessThanOrEqualTo(5));
    expect((after.left - before.left).abs(), lessThanOrEqualTo(5));
    expect((after.top - before.top).abs(), lessThanOrEqualTo(5));
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    expect(find.byType(PhotoDetailsSession), findsNothing);
    expect(cardImage(items.first), findsOneWidget);
  });

  testWidgets(
    'scrolled-out preview fades in place without a panel-sized flight',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b5-scroll-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 1);
      await openCard(tester, items.single);
      final detailsScrollable = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(Scrollable),
      );
      expect(detailsScrollable, findsWidgets);
      await tester.drag(detailsScrollable.first, const Offset(0, -800));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await closeDetails(tester, settle: false);
      await tester.pump(const Duration(milliseconds: 16));
      final flight = flightRect(tester);
      if (flight != null) {
        expect(flight.width, lessThan(200));
        expect(flight.height, lessThan(200));
      }
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
      expect(find.byKey(photoDetailsFlightKey), findsNothing);
    },
  );

  testWidgets('resizing during open still fades details on close', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-resize-close-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 1,
      size: const Size(1024, 800),
    );
    await openCard(tester, items.single, settle: false);
    await tester.pump(const Duration(milliseconds: 60));
    tester.view.physicalSize = const Size(980, 800);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pumpAndSettle();
    expect(detailsOpacity(tester), 1.0);

    await closeDetails(tester, settle: false);
    await tester.pump(const Duration(milliseconds: 95));
    final halfway = detailsOpacity(tester);
    expect(halfway, inExclusiveRange(0.0, 1.0));
    await tester.pump(const Duration(milliseconds: 75));
    expect(detailsOpacity(tester), lessThan(halfway));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoDetailsSession), findsNothing);
  });

  testWidgets('resize mid-flight never shows two moving photos', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-resize-flight-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(tester, temp, count: 1);
    await tester.tap(card(items.single));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    tester.view.physicalSize = const Size(1024, 800);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    final flightCount = find.byKey(photoDetailsFlightKey).evaluate().length;
    expect(flightCount, lessThanOrEqualTo(1));
    if (flightCount == 1) {
      final preview = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(QueuePhotoThumbnail),
      );
      if (tester.any(preview)) {
        final opacity = tester.widget<Opacity>(
          find.ancestor(of: preview, matching: find.byType(Opacity)).first,
        );
        expect(opacity.opacity, 0);
      }
    }
    await tester.pump(const Duration(milliseconds: 260));
    await closeDetails(tester);
  });

  testWidgets('pressing a child remove button does not scale the card', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-press-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 1,
      size: const Size(1024, 800),
    );
    final before = tester.getTopLeft(card(items.single));
    final gesture = await tester.startGesture(
      tester.getCenter(find.byTooltip('移出队列')),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final during = tester.getTopLeft(card(items.single));
    expect(during.dx, closeTo(before.dx, 0.5));
    expect(during.dy, closeTo(before.dy, 0.5));
    await gesture.up();
    await tester.pump();
  });

  testWidgets('early details dismiss does not block later conversion', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-early-dismiss-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 2,
      size: const Size(1024, 800),
    );
    await tester.tap(card(items.first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    expect(find.byType(PhotoDetailsSession), findsNothing);
    expect(homeState(tester).photoPlanRefreshInProgress, isFalse);
    final retryItem = homeState(tester).queueItems.last;
    retryItem.status = QueueItemStatus.failed;
    tester.element(find.byType(HomePage)).markNeedsBuild();
    await tester.pump();
    expect(find.byTooltip('重新尝试'), findsWidgets);
    await tester.tap(find.byTooltip('重新尝试').first);
    await tester.pump();
    final confirm = find.byKey(const Key('preflight-dialog'));
    if (tester.any(confirm)) {
      await tester.tap(
        find.descendant(of: confirm, matching: find.byKey(const Key('preflight-confirm'))),
      );
      await tester.pump();
    }
    await pumpReal(tester, const Duration(milliseconds: 120));
    expect(
      homeState(tester).isProcessing ||
          retryItem.status == QueueItemStatus.running ||
          retryItem.status == QueueItemStatus.converted ||
          retryItem.status == QueueItemStatus.failed &&
              retryItem.errorMessage != null,
      isTrue,
    );
  });

  testWidgets(
    'desktop grid keeps badges outside the thumbnail and actions reachable',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-grid-card-');
      addTearDown(() => temp.delete(recursive: true));
      final item = (await seedQueue(
        tester,
        temp,
        count: 1,
        size: const Size(1200, 820),
      )).single;
      await tester.pumpAndSettle();
      for (final size in [
        const Size(1200, 820),
        const Size(800, 750),
        const Size(600, 840),
      ]) {
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = size.width == 600
            ? 2
            : 1;
        await tester.pumpAndSettle();
        final photo = tester.getRect(cardImage(item));
        final badges = tester.getRect(find.byType(QueueSourceLabels));
        expect(badges.top, greaterThan(photo.bottom));
        expect(
          tester.getSize(find.byTooltip('移出队列')).shortestSide,
          greaterThanOrEqualTo(36),
        );
        expect(find.byTooltip('照片详情').hitTestable(), findsOneWidget);
        expect(
          find.byKey(const Key('library-add')).hitTestable(),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'wide photo list follows detail edits, viewer paging and resizes',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-photo-list-');
      addTearDown(() => temp.delete(recursive: true));
      const size = Size(1200, 820);
      final items = await seedQueue(tester, temp, size: size);
      await openCard(tester, items.first);
      await tester.pumpAndSettle();
      final sidebar = find.byKey(const Key('photo-sidebar'));
      final toggle = find.byKey(const Key('photo-sidebar-toggle'));
      Finder row(int index) =>
          find.byKey(ValueKey('sidebar-photo-${items[index].id}'));
      String previewId() => tester
          .widget<PhotoPreviewCard>(find.byType(PhotoPreviewCard))
          .item
          .id;

      expect(tester.widget<ColorOsSidebarItem>(row(0)).selected, isTrue);
      expect(
        tester.getRect(sidebar).right,
        lessThanOrEqualTo(tester.getRect(find.byType(PhotoPreviewCard)).left),
      );
      tester.view.physicalSize = const Size(1032, 1376);
      await tester.pumpAndSettle();
      final labels = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(QueueSourceLabels),
      );
      expect(
        tester.getRect(labels).top -
            tester.getRect(find.byType(PreviewCaption)).bottom,
        closeTo(10, 1),
      );
      expect(find.text('完整路径'), findsNothing);
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      await tester.tap(row(1));
      await tester.pumpAndSettle();
      expect(previewId(), items[1].id);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(previewId(), items[2].id);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      final session = find.byType(PhotoDetailsSession);
      final dropdown = find.descendant(
        of: session,
        matching: find.byType(ColorOsDropdown<OutputTarget>),
      );
      if (tester.any(dropdown)) {
        await tester.tap(dropdown);
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('ISO HDR JPEG').last);
      await tester.pumpAndSettle();
      expect(items[1].hasCustomPhotoSettings, isTrue);
      expect(items[0].hasCustomPhotoSettings, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(sidebar, findsNothing);
      expect(previewId(), items[1].id);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(480, 780);
      await tester.pumpAndSettle();
      expect(sidebar, findsNothing);
      expect(previewId(), items[1].id);
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(tester.widget<ColorOsSidebarItem>(row(1)).selected, isTrue);
      await tester.tap(find.byKey(const Key('photo-preview-open')));
      await tester.pumpAndSettle();
      await tester.drag(
        find.byKey(const Key('photo-viewer')),
        const Offset(-850, 0),
      );
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(previewId(), items[2].id);
      expect(tester.widget<ColorOsSidebarItem>(row(2)).selected, isTrue);
      expect(items[2].hasCustomPhotoSettings, isFalse);
      await closeDetails(tester);
    },
    variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}),
  );

  testWidgets(
    'sidebar keeps Android motion and Portable edits on their own photos',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-sidebar-settings-');
      addTearDown(() => temp.delete(recursive: true));
      final still = await writeJpeg(tester, '${temp.path}/in/still.jpg');
      final motion = await tester.runAsync(
        () => motionSample().copy('${temp.path}/in/motion.jpg'),
      );
      QueuePhotoThumbnail.cache[motion!.path] = _pngB;
      await pumpApp(
        tester,
        temp,
        size: const Size(1320, 880),
        prefs: const {'applePhotographicStyles3': true},
      );
      await dropFiles(tester, [motion.path, still.path], 2);
      final queue = homeState(tester).queueItems;
      final clip = queue.singleWhere((e) => e.motionPhoto != null);
      final photo = queue.singleWhere((e) => e.motionPhoto == null);
      await openCard(tester, clip);
      await tester.pumpAndSettle();

      Future<void> select(QueueItem item) async {
        await tester.tap(find.byKey(ValueKey('sidebar-photo-${item.id}')));
        await tester.pumpAndSettle();
      }

      Future<void> change(Finder field, String option) async {
        await tester.ensureVisible(field);
        await tester.pumpAndSettle();
        await tester.tap(field);
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byKey(const Key('coloros-options')),
            matching: find.text(option),
          ),
        );
        await tester.pumpAndSettle();
      }

      await change(find.byType(ColorOsDropdown<String>).first, 'Android 动态照片');
      await change(find.byType(ColorOsDropdown<AndroidMotionTarget>), '小米');
      await select(photo);
      expect(find.byType(ColorOsDropdown<MotionFormat>), findsNothing);
      await change(find.byKey(const Key('styles3-backend')), 'Portable');
      await change(find.byKey(const Key('styles3-profile')), 'high-quality');
      await select(clip);
      expect(find.text('小米'), findsWidgets);
      expect(find.byKey(const Key('styles3-backend')), findsNothing);
      await select(photo);
      expect(find.text('high-quality'), findsWidgets);
      expect(clip.androidMotionOverride?.target, AndroidMotionTarget.xiaomi);
      expect(clip.photoOptions, isNull);
      expect(photo.androidMotionOverride, isNull);
      expect(
        photo.photoOptions?.styles3Options.backend,
        Styles3Backend.portable,
      );
      expect(photo.photoOptions?.styles3Options.modelProfile, 'high-quality');
      await closeDetails(tester);
    },
  );

  testWidgets(
    'selecting an offscreen photo brings its grid card and focus back',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-photo-list-scroll-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 8,
        size: const Size(880, 600),
      );
      await openCard(tester, items.first);
      await tester.pumpAndSettle();
      final last = items.last;
      final row = find.byKey(ValueKey('sidebar-photo-${last.id}'));
      await tester.drag(
        find.byKey(const Key('photo-sidebar')),
        const Offset(0, -350),
      );
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();
      await closeDetails(tester);
      await tester.pumpAndSettle();
      expect(card(last).hitTestable(), findsOneWidget);
      final focus = tester.widget<FocusableActionDetector>(
        find
            .ancestor(
              of: card(last),
              matching: find.byType(FocusableActionDetector),
            )
            .first,
      );
      expect(focus.focusNode?.hasFocus, isTrue);
    },
    variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}),
  );

  testWidgets(
    'leaving the viewer keeps the new detail and returns focus to that card',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-viewer-focus-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 3,
        size: const Size(390, 844),
      );
      await openCard(tester, items.first);
      await tester.tap(find.byKey(const Key('photo-preview-open')));
      await tester.pumpAndSettle();
      final viewer = find.byKey(const Key('photo-viewer'));
      await tester.drag(viewer, const Offset(-235, 5));
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      final session = find.byType(PhotoDetailsSession);
      final selected = items[1];
      expect(
        find.descendant(of: session, matching: find.text(selected.fileName)),
        findsOneWidget,
      );
      final thumb = tester.widget<QueuePhotoThumbnail>(
        find.descendant(
          of: session,
          matching: find.byType(QueuePhotoThumbnail),
        ),
      );
      expect(thumb.inputPath, selected.inputPath);
      await closeDetails(tester);
      final focus = tester.widget<FocusableActionDetector>(
        find
            .ancestor(
              of: card(selected),
              matching: find.byType(FocusableActionDetector),
            )
            .first,
      );
      expect(focus.focusNode?.hasFocus, isTrue);
    },
  );

  testWidgets(
    'source toggle updates card bytes, takeoff, return thumbnail, and redo',
    (tester) async {
      QueuePhotoThumbnail.debugForceShowToggle = true;
      final temp = await makeTemp(tester, 'xdremux-b5-toggle-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 1,
        size: const Size(1024, 800),
      );
      final item = items.single;
      final output = await writeJpeg(tester, '${temp.path}/out/photo-0.jpg');
      QueuePhotoThumbnail.cache[item.inputPath] = _pngA;
      QueuePhotoThumbnail.cache[output.path] = _pngB;
      item.outputPath = output.path;
      item.status = QueueItemStatus.converted;
      tester.element(find.byType(HomePage)).markNeedsBuild();
      await tester.pump();
      await tester.pump();

      Uint8List cardBytes() {
        final image = tester.widget<Image>(
          find.descendant(of: card(item), matching: find.byType(Image)).first,
        );
        return (image.image as MemoryImage).bytes;
      }

      expect(cardBytes(), _pngB);
      expect(find.text('转换后'), findsOneWidget);
      await tester.tap(find.text('转换后'));
      await tester.pump();
      await tester.pump();
      expect(cardBytes(), _pngA);
      expect(find.text('源'), findsOneWidget);

      await openCard(tester, item, settle: false);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byKey(photoDetailsFlightKey), findsOneWidget);
      final takeoff = tester
          .widgetList<Image>(
            find.descendant(
              of: find.byKey(photoDetailsFlightKey),
              matching: find.byType(Image),
            ),
          )
          .map((image) => (image.image as MemoryImage).bytes)
          .toList();
      expect(takeoff, contains(_pngA));
      expect(takeoff, isNot(contains(_pngB)));
      await closeDetails(tester);
      expect(cardBytes(), _pngA);

      await tester.tap(find.text('源'));
      await tester.pump();
      await tester.pump();
      expect(cardBytes(), _pngB);

      item.status = QueueItemStatus.running;
      tester.element(find.byType(HomePage)).markNeedsBuild();
      await tester.pump();
      QueuePhotoThumbnail.invalidate(output.path);
      QueuePhotoThumbnail.cache[output.path] = _pngA;
      item.status = QueueItemStatus.converted;
      tester.element(find.byType(HomePage)).markNeedsBuild();
      await tester.pump();
      await tester.pump();
      expect(cardBytes(), _pngA);
      expect(cardBytes(), isNot(_pngB));
    },
  );

  testWidgets('interrupted open keeps details opacity continuous', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'xdremux-b5-opacity-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(tester, temp, count: 1);
    for (final fraction in [0.25, 0.50, 0.75]) {
      await tester.tap(card(items.single));
      await tester.pump();
      await tester.pump(Duration(milliseconds: (300 * fraction).round()));
      final beforeRect = flightRect(tester);
      final beforeOpacity = detailsOpacity(tester);
      expect(beforeRect, isNotNull);
      await tester.binding.handlePopRoute();
      await tester.pump();
      final afterRect = flightRect(tester);
      final afterOpacity = detailsOpacity(tester);
      expect(afterRect, isNotNull);
      expect((afterRect!.left - beforeRect!.left).abs(), lessThanOrEqualTo(5));
      expect((afterRect.top - beforeRect.top).abs(), lessThanOrEqualTo(5));
      expect((afterRect.width - beforeRect.width).abs(), lessThanOrEqualTo(5));
      expect(
        (afterRect.height - beforeRect.height).abs(),
        lessThanOrEqualTo(5),
      );
      expect((afterOpacity - beforeOpacity).abs(), lessThanOrEqualTo(0.01));
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(find.byType(PhotoDetailsSession), findsNothing);
    }
  });
  double cardOpacity(WidgetTester tester, QueueItem item) => tester
      .widget<Opacity>(
        find.ancestor(of: card(item), matching: find.byType(Opacity)).first,
      )
      .opacity;

  for (final narrow in [true, false]) {
    testWidgets(
      'queue motion: entry and removal retain photo identity (narrow=$narrow)',
      (tester) async {
        final temp = await makeTemp(tester, 'queue-shift-');
        addTearDown(() => temp.delete(recursive: true));
        final items = await seedQueue(
          tester,
          temp,
          count: 3,
          size: narrow ? const Size(390, 920) : const Size(1024, 800),
        );
        final next = items[1];
        final initial = cardOpacity(tester, next);
        await tester.pump(const Duration(milliseconds: 75));
        expect(cardOpacity(tester, next), inExclusiveRange(initial, 1.0));
        await tester.pumpAndSettle();
        await openCard(tester, next);
        await closeDetails(tester);
        await tester.pumpAndSettle();
        final before = tester.getTopLeft(card(next));
        final target = tester.getTopLeft(card(items.first));
        final state = tester.state<QueuePhotoThumbnailState>(cardImage(next));
        if (narrow) {
          await tester.tap(
            find.descendant(
              of: card(items.first),
              matching: find.byTooltip('项目操作'),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('移出队列'));
        } else {
          await tester.tap(
            find.descendant(
              of: card(items.first),
              matching: find.byTooltip('移出队列'),
            ),
          );
        }
        await tester.pump();
        await tester.pump();
        expect(homeState(tester).queueItems.map((x) => x.id), [
          next.id,
          items.last.id,
        ]);
        expect(
          tester.getTopLeft(card(next)),
          offsetMoreOrLessEquals(before, epsilon: 1),
        );
        await tester.pump(const Duration(milliseconds: 65));
        final mid = tester.getTopLeft(card(next));
        expect(
          (mid - target).distance,
          inExclusiveRange(0, (before - target).distance),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(card(next)),
          offsetMoreOrLessEquals(target, epsilon: 1),
        );
        expect(
          tester.state<QueuePhotoThumbnailState>(cardImage(next)),
          same(state),
        );
        expect(cardOpacity(tester, next), 1);
        if (narrow) {
          expect(
            tester
                .widget<MobileQueueCard>(find.byType(MobileQueueCard).first)
                .isSelected,
            isTrue,
          );
        }
        await openCard(tester, next);
        await closeDetails(tester);
      },
    );
  }

  testWidgets('queue motion: reduced motion skips entry and removal', (
    tester,
  ) async {
    final temp = await makeTemp(tester, 'queue-immediate-');
    addTearDown(() => temp.delete(recursive: true));
    final items = await seedQueue(
      tester,
      temp,
      count: 2,
      size: const Size(1024, 800),
      disableAnimations: true,
    );
    final target = tester.getTopLeft(card(items.first));
    expect(cardOpacity(tester, items.last), 1);
    await tester.tap(find.byTooltip('移出队列').first);
    await tester.pump();
    expect(tester.getTopLeft(card(items.last)), target);
    expect(homeState(tester).queueItems.single.id, items.last.id);
  });

  testWidgets(
    'queue motion: bulk intake stays lazy and scrolling does not replay entry',
    (tester) async {
      final temp = await makeTemp(tester, 'queue-bulk-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(tester, temp, count: 16);
      expect(card(items.last), findsNothing);
      expect(cardOpacity(tester, items.first), 1);
      final list = find
          .descendant(
            of: find.byKey(const PageStorageKey('photo-queue-list')),
            matching: find.byType(Scrollable),
          )
          .first;
      final scroll = tester.state<ScrollableState>(list).position;
      // The lazy list updates its extent while newly imported rows are built.
      await tester.scrollUntilVisible(card(items.last), 320, scrollable: list);
      await tester.pump();
      expect(card(items.first), findsNothing);
      expect(cardOpacity(tester, items.last), 1);
      scroll.jumpTo(0);
      await tester.pump();
      expect(cardOpacity(tester, items.first), 1);
    },
  );
  testWidgets(
    'queue motion: hover and keyboard activate only the focused card',
    (tester) async {
      final temp = await makeTemp(tester, 'queue-focus-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 2,
        size: const Size(1024, 800),
      );
      await tester.pumpAndSettle();
      Border? outline(QueueItem item) =>
          cardDecoration(tester, item).border as Border?;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(card(items.last)));
      await tester.pumpAndSettle();
      expect(outline(items.last)?.top.width, 1);
      expect(outline(items.first), isNull);
      await mouse.moveTo(const Offset(1, 1));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      Focus.of(tester.element(card(items.last))).requestFocus();
      await tester.pumpAndSettle();
      expect(
        Focus.of(tester.element(card(items.last))).hasPrimaryFocus,
        isTrue,
      );
      expect(outline(items.last)?.top.width, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        items.last.id,
      );
      await closeDetails(tester);
      expect(find.byType(PhotoDetailsSession), findsNothing);
    },
  );
  for (final width in [390, 1024]) {
    testWidgets('queue motion: no first-frame jump at end of scroll $width', (
      tester,
    ) async {
      final temp = await makeTemp(tester, 'queue-tail-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 10,
        size: Size(width.toDouble(), 800),
      );
      await tester.pumpAndSettle();
      final scroll = tester
          .state<ScrollableState>(
            find
                .ancestor(
                  of: card(items.first),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      final last = items.last;
      final prev = items[items.length - 2];
      final start = tester.getTopLeft(card(last));

      homeState(tester).removeQueueItem(prev.id);
      await tester.pump();
      final first = tester.getTopLeft(card(last));
      await tester.pumpAndSettle();
      expect(first, offsetMoreOrLessEquals(start, epsilon: 1));
      expect(tester.getTopLeft(card(last)).dy, closeTo(start.dy, 1));
      expect(homeState(tester).queueItems.last.id, last.id);
    });
  }

  testWidgets(
    'queue motion: clear completed restores a kept-alive offscreen card',
    (tester) async {
      final temp = await makeTemp(tester, 'queue-focused-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 15,
        size: const Size(1024, 800),
      );
      final survivor = items.last;
      for (final item in items.take(items.length - 1)) {
        item.status = QueueItemStatus.skippedExisting;
      }
      survivor.status = QueueItemStatus.failed;
      tester.element(find.byType(HomePage)).markNeedsBuild();
      await tester.pumpAndSettle();
      final target = tester.getTopLeft(card(items.first));
      final scroll = tester
          .state<ScrollableState>(
            find
                .ancestor(
                  of: card(items.first),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      final details = find.descendant(
        of: card(survivor),
        matching: find.byIcon(Icons.info_outline),
      );
      final strategy = FocusManager.instance.highlightStrategy;
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() => FocusManager.instance.highlightStrategy = strategy);
      final focus = Focus.of(tester.element(details));
      focus.requestFocus();
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(card(items.first), findsOneWidget);
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清除已完成'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect(homeState(tester).queueItems.single.id, survivor.id);
      expect(
        tester.getTopLeft(card(survivor)),
        offsetMoreOrLessEquals(target, epsilon: 1),
      );
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PhotoDetailsSession>(find.byType(PhotoDetailsSession))
            .itemId,
        survivor.id,
      );
      await closeDetails(tester);
    },
  );

  testWidgets(
    'successive middle cards keep identity and restore the current card after 1024-480-1024',
    (tester) async {
      final temp = await makeTemp(tester, 'xdremux-b54-successive-');
      addTearDown(() => temp.delete(recursive: true));
      final items = await seedQueue(
        tester,
        temp,
        count: 10,
        size: const Size(1024, 800),
      );
      final ids = items.map((item) => item.id).toList();
      final session = find.byType(PhotoDetailsSession);
      for (final item in items.sublist(4, 7)) {
        await tester.scrollUntilVisible(card(item), 120);
        await tester.pumpAndSettle();
        final source = tester.getRect(cardImage(item));
        await tester.tapAt(source.center);
        await tester.pumpAndSettle();
        await pumpReal(tester);

        void checkTarget() {
          final details = tester.widget<PhotoDetailsSession>(session);
          expect(details.itemId, item.id);
          expect(
            find.descendant(of: session, matching: find.text(item.fileName)),
            findsWidgets,
          );
          expect(
            find.descendant(of: session, matching: find.text('转换这张')),
            findsOneWidget,
          );
        }

        checkTarget();
        if (item == items[6]) {
          for (final width in [480.0, 1024.0]) {
            tester.view.physicalSize = Size(width, 800);
            await tester.pumpAndSettle();
            checkTarget();
          }
        }
        await closeDetails(tester);
        expect(session, findsNothing);
        expect(find.byKey(photoDetailsScrimKey), findsNothing);
        expect(find.byKey(photoDetailsFlightKey), findsNothing);
        expect(card(item), findsOneWidget, reason: item.fileName);
        final focus = tester.widget<FocusableActionDetector>(
          find
              .ancestor(
                of: card(item),
                matching: find.byType(FocusableActionDetector),
              )
              .first,
        );
        expect(focus.focusNode?.hasFocus, isTrue);
        expect(tester.getRect(cardImage(item)), source);
      }

      final state = homeState(tester);
      expect(state.queueItems.map((item) => item.id), ids);
      expect(
        state.queueItems.every(
          (item) =>
              item.status == QueueItemStatus.pending &&
              !item.hasCustomPhotoSettings,
        ),
        isTrue,
      );
      expect(state.lastCompletedRound, isNull);
    },
  );
}
