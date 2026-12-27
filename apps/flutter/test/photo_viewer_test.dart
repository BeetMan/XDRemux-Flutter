import 'dart:async';

// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/photo_preview.dart';
import 'package:xdremux/widgets/photo_preview.dart';
import 'package:xdremux/widgets/photo_viewer.dart';
import 'package:xdremux/widgets/queue_photo_thumbnail.dart';

class _TestFrame extends PreviewFrame {
  _TestFrame(this.comparisons, bool screen)
    : super(width: 1200, height: 900, displayHdr: screen, hasGainMap: true);

  final List<bool> comparisons;
  @override
  void compare(bool sdr) => comparisons.add(sdr);
}

void main() {
  test('detail fits landscape, portrait, narrow strips and wide panes', () {
    const viewport = Size(360, 600);
    expect(previewCardSize(4 / 3, viewport), const Size(360, 270));
    expect(previewCardSize(3 / 4, viewport), const Size(315, 420));
    expect(previewCardSize(8, viewport), const Size(360, 120));
    expect(previewCardSize(.1, viewport), const Size(160, 420));
    expect(previewCardSize(double.nan, viewport), const Size(360, 270));
    expect(
      previewCardSize(2, const Size(600, 240), sideBySide: true),
      const Size(480, 240),
    );
  });

  final surface = find.byKey(const Key('photo-viewer'));
  final tapped = find.byKey(const Key('photo-preview-open'));
  final documents = [
    for (final id in ['A', 'B', 'C'])
      QueueItem(
        id: id,
        inputPath: '/source/$id.heic',
        outputPath: '/output/$id.jpg',
      ),
  ];
  final reads = <String>[];
  final comparisons = <bool>[];
  final visits = <String>[];

  Future<void> open(
    WidgetTester tester, {
    bool screen = true,
    bool viewer = true,
    Future<PreviewFrame?> Function(String)? decode,
  }) async {
    reads.clear();
    visits.clear();
    comparisons.clear();
    for (final item in documents) {
      QueuePhotoThumbnail.cache[item.inputPath] = null;
    }
    final controller = PhotoPreviewController(
      decode:
          decode ??
          (path) async {
            reads.add(path);
            return _TestFrame(comparisons, screen);
          },
    );
    addTearDown(() {
      controller.dispose();
      for (final item in documents) {
        QueuePhotoThumbnail.cache.remove(item.inputPath);
      }
    });
    controller.select(previewRequestFor(documents.first));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Material(
            child: PhotoPreviewCard(
              controller: controller,
              item: documents.first,
              availableHeight: 500,
              openViewer: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (context) => PhotoViewer(
                    items: documents,
                    initialIndex: 0,
                    preview: controller,
                    onChanged: (item) {
                      visits.add(item.id);
                      controller.select(previewRequestFor(item));
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (viewer) {
      await tester.tap(tapped);
      await tester.pumpAndSettle();
      expect(surface, findsOneWidget);
    }
  }

  double zoom(WidgetTester tester) => tester
      .widget<AnimatedContainer>(find.byKey(const Key('photo-zoom')))
      .transform!
      .entry(0, 0);

  Future<void> doubleTap(WidgetTester tester) async {
    await tester.tap(surface);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(surface);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'captions, file names and range changes stay outside the camera frame',
    (tester) async {
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(440, 744);
      await open(tester, viewer: false);
      final caption = find.byType(PreviewCaption);
      expect(
        tester.getRect(caption).top,
        greaterThan(tester.getRect(tapped).bottom),
      );
      await tester.tap(tapped);
      await tester.pumpAndSettle();
      for (final size in [
        const Size(440, 744),
        const Size(844, 390),
        const Size(1200, 820),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        final canvas = tester.getRect(surface);
        expect(
          tester.getRect(find.text('A.heic')).bottom,
          lessThan(canvas.top),
        );
        expect(tester.getRect(find.text('1 / 3')).bottom, lessThan(canvas.top));
        expect(tester.getRect(caption).top, greaterThan(canvas.bottom));
        final hold = await tester.startGesture(canvas.center);
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          tester.getRect(find.text('SDR')).top,
          greaterThan(canvas.bottom),
        );
        expect(tester.getRect(surface), canvas);
        await hold.up();
        await tester.pumpAndSettle();
        expect(tester.getRect(surface), canvas);
      }
    },
  );

  testWidgets(
    'a transparent menu keeps the detail frame until the viewer covers it',
    (tester) async {
      await open(tester, viewer: false);
      final detail = find.descendant(
        of: find.byType(PhotoPreviewCard, skipOffstage: false),
        matching: find.byType(PreviewPixels, skipOffstage: false),
        skipOffstage: false,
      );
      PreviewFrame? frame() => tester.widget<PreviewPixels>(detail).frame;
      final original = frame();
      expect(original?.isHdr, isTrue);
      final menu = showGeneralDialog<void>(
        context: tester.element(tapped),
        barrierColor: Colors.transparent,
        pageBuilder: (_, animation, secondary) =>
            const Center(child: SizedBox.square(dimension: 100)),
      );
      await tester.pumpAndSettle();
      expect(frame(), same(original));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await menu;
      expect(frame(), same(original));
      await tester.tap(tapped);
      await tester.pumpAndSettle();
      expect(frame(), isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(frame(), same(original));
      expect(reads, hasLength(1));
    },
  );

  testWidgets(
    'hold on card compares the actual base without opening, cancel restores HDR',
    (tester) async {
      await open(tester, viewer: false);
      final press = await tester.startGesture(tester.getCenter(tapped));
      await tester.pump(const Duration(milliseconds: 175));
      expect(comparisons, isEmpty);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('SDR'), findsOneWidget);
      await press.cancel();
      await tester.pumpAndSettle();
      expect(find.text('HDR'), findsOneWidget);
      expect(comparisons, [true, false]);
      expect(surface, findsNothing);
    },
  );

  testWidgets(
    'hiding controls keeps a narrow shade behind white system icons',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.viewPadding = const FakeViewPadding(top: 48);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetViewPadding);
      await open(tester);
      final shade = find.byKey(const Key('photo-status-shade'));
      expect(shade, findsOneWidget);
      expect(find.text('1 / 3'), findsOneWidget);
      await doubleTap(tester);
      await tester.tap(surface);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsNothing);
      expect(
        tester.getRect(shade),
        Rect.fromLTWH(0, 0, tester.getSize(surface).width, 68),
      );
      expect(zoom(tester), 2.5);
      await tester.tapAt(const Offset(400, 46));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(shade, findsOneWidget);
      expect(find.text('1 / 3'), findsOneWidget);
      expect(zoom(tester), 2.5);
    },
  );

  testWidgets(
    'opening reuses the card, single tap hides chrome and a double tap keeps it hidden',
    (tester) async {
      await open(tester);
      expect(reads, [documents.first.inputPath]);
      expect(find.text('1 / 3'), findsOneWidget);
      await tester.tap(surface);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsNothing);
      await doubleTap(tester);
      expect(zoom(tester), 2.5);
      expect(find.text('1 / 3'), findsNothing);
      await doubleTap(tester);
      expect(zoom(tester), 1);
      await tester.tap(surface);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsOneWidget);
    },
  );

  testWidgets('while zoomed, pan and a stationary hold never dismiss or page', (
    tester,
  ) async {
    await open(tester);
    await doubleTap(tester);
    await tester.drag(surface, const Offset(-270, 20));
    await tester.pumpAndSettle();
    await tester.drag(surface, const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(zoom(tester), 2.5);
    expect(visits, isEmpty);
    final hold = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 300));
    expect(comparisons, [true]);
    await hold.moveBy(const Offset(-220, 0));
    await hold.up();
    await tester.pumpAndSettle();
    expect(comparisons, [true, false]);
    expect(zoom(tester), 2.5);
    expect(visits, isEmpty);
    expect(find.text('HDR'), findsOneWidget);
  });

  testWidgets('pinch zooms the fitted image and viewport changes reset it', (
    tester,
  ) async {
    await open(tester);
    final center = tester.getCenter(surface);
    final left = await tester.startGesture(
      center - const Offset(60, 0),
      pointer: 1,
    );
    final right = await tester.startGesture(
      center + const Offset(60, 0),
      pointer: 2,
    );
    await left.moveBy(const Offset(-60, 0));
    await right.moveBy(const Offset(60, 0));
    await tester.pump();
    await left.up();
    await right.up();
    await tester.pumpAndSettle();
    expect(zoom(tester), greaterThan(1.5));
    expect(visits, isEmpty);
    expect(comparisons, isEmpty);
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(900, 1200);
    await tester.pumpAndSettle();
    expect(zoom(tester), 1);
  });

  testWidgets('pulling back before release discards the tentative page', (
    tester,
  ) async {
    await open(tester);
    final drag = await tester.startGesture(tester.getCenter(surface));
    await drag.moveBy(const Offset(-60, 0));
    await tester.pump();
    expect(reads, [documents.first.inputPath]);
    await drag.moveBy(const Offset(-210, 0));
    await tester.pump();
    expect(reads, [documents.first.inputPath, documents[1].inputPath]);
    expect(visits, isEmpty);
    await drag.moveBy(const Offset(260, 0));
    await tester.pump(const Duration(milliseconds: 200));
    await drag.up();
    await tester.pumpAndSettle();
    expect(visits, isEmpty);
    expect(find.text('A.heic'), findsOneWidget);
    await tester.drag(surface, const Offset(-380, 0));
    await tester.pumpAndSettle();
    expect(reads, [
      documents.first.inputPath,
      documents[1].inputPath,
      documents[1].inputPath,
    ]);
    expect(visits, ['B']);
  });

  testWidgets(
    'a pending HDR page and an SDR page keep the visible photo in sync',
    (tester) async {
      final delayed = Completer<PreviewFrame?>();
      final frames = [
        _TestFrame(comparisons, true),
        _TestFrame(comparisons, true),
        PreviewFrame(
          width: 600,
          height: 900,
          displayHdr: true,
          hasGainMap: false,
        ),
      ];
      await open(
        tester,
        decode: (path) async {
          final index = documents.indexWhere((item) => item.inputPath == path);
          return index == 1 ? delayed.future : frames[index];
        },
      );
      void expectPage(int index, PreviewFrame? frame) {
        final pixels = tester.widget<PreviewPixels>(
          find.descendant(of: surface, matching: find.byType(PreviewPixels)),
        );
        expect(pixels.item, same(documents[index]));
        expect(pixels.frame, same(frame));
        expect(find.text(documents[index].fileName), findsOneWidget);
      }

      await tester.drag(surface, const Offset(-380, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      await tester.pump();
      expectPage(1, null);
      delayed.complete(frames[1]);
      await tester.pumpAndSettle();
      expectPage(1, frames[1]);
      await tester.longPress(surface);
      await tester.pumpAndSettle();
      expect(comparisons, [true, false]);
      await tester.drag(surface, const Offset(-380, 0));
      await tester.pumpAndSettle();
      expectPage(2, frames[2]);
      await tester.longPress(surface);
      await tester.pumpAndSettle();
      expectPage(2, frames[2]);
      expect(comparisons, [true, false]);
    },
  );

  testWidgets('swipe loads one settled page, down dismisses only when fitted', (
    tester,
  ) async {
    await open(tester);
    await tester.drag(surface, const Offset(-380, 0));
    expect(reads, [documents.first.inputPath, documents[1].inputPath]);
    expect(visits, isEmpty);
    await tester.pumpAndSettle();
    expect(visits, ['B']);
    expect(find.text('B.heic'), findsOneWidget);
    expect(find.text('2 / 3'), findsOneWidget);
    expect(reads, [documents.first.inputPath, documents[1].inputPath]);
    expect(comparisons, isEmpty);
    await tester.drag(surface, const Offset(0, 175));
    await tester.pumpAndSettle();
    expect(surface, findsNothing);
  });

  testWidgets('keyboard navigation stays within the queue, Escape closes', (
    tester,
  ) async {
    await open(tester);
    for (final key in [
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
    expect(visits, ['B', 'C', 'B']);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(surface, findsNothing);
  });

  testWidgets('a gain map on an SDR display never offers a fake comparison', (
    tester,
  ) async {
    await open(tester, screen: false);
    expect(find.textContaining('当前显示 SDR'), findsOneWidget);
    expect(find.text('HDR'), findsNothing);
    await tester.longPress(surface);
    await tester.pumpAndSettle();
    expect(comparisons, isEmpty);
    expect(find.text('SDR'), findsNothing);
    expect(find.text('1 / 3'), findsOneWidget);
  });
}
