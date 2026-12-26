import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/widgets/queue_photo_thumbnail.dart';

void main() {
  testWidgets(
    'narrow desktop card exposes details and one output action entry',
    (tester) async {
      tester.view.physicalSize = const Size(480, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final config = ConversionConfig()..outputTarget = OutputTarget.appleHeic;
      final item =
          QueueItem(
              id: 'details-entry',
              inputPath: '/missing/details-entry.heic',
              outputPath: '/out/details-entry.heic',
              status: QueueItemStatus.converted,
              completedTarget: OutputTarget.appleHeic,
              completedMotionPhotoMode: MotionPhotoMode.livePhotoPair,
              motionPhoto: const MotionPhotoSummary(
                kind: 'oppoLivePhoto',
                stillBytes: 100,
                videoBytes: 100,
                streamCount: 2,
              ),
            )
            ..publishedOutputPaths.addAll([
              '/out/details-entry.heic',
              '/out/details-entry.mov',
            ]);
      item.updatePhotoOptions(
        config,
        (options) => options.copyWith(outputTarget: OutputTarget.appleHeic),
      );
      final plan = buildPhotoQueuePlanSnapshot([
        item,
      ], config).byItemId[item.id];
      var detailsTaps = 0;
      var outputActionTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 480,
              child: MobileQueueCard(
                item: item,
                plan: plan,
                isSelected: false,
                onTap: () {},
                onDetails: () => detailsTaps++,
                onOutputActions: () => outputActionTaps++,
                onRetry: () {},
                onRemove: () {},
                onMotionModeChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('Apple 实况'), findsWidgets);
      expect(find.text('自定义'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.info_outline));
      await tester.pumpAndSettle();
      expect(detailsTaps, 1);

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text('成品操作'), findsOneWidget);
      await tester.tap(find.text('成品操作'));
      await tester.pumpAndSettle();
      expect(outputActionTaps, 1);
    },
  );

  testWidgets('a static queue card shows its planned output once', (
    tester,
  ) async {
    final config = ConversionConfig()..outputTarget = OutputTarget.oppoHeic;
    final item = QueueItem(
      id: 'static',
      inputPath: '/missing/static.heic',
      outputPath: '/out/static.heic',
    );
    final plan = buildPhotoQueuePlanSnapshot([item], config).byItemId[item.id]!;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: MobileQueueCard(
              item: item,
              plan: plan,
              isSelected: false,
              onTap: () {},
              onRetry: () {},
              onRemove: () {},
              onMotionModeChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('OPPO 兼容 HEIC'), findsOneWidget);
    expect(find.byTooltip('选择输出方式'), findsNothing);
  });

  testWidgets('redo-pending card keeps output and re-convert actions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(480, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final item = QueueItem(
      id: 'redo-card',
      inputPath: '/missing/redo-card.heic',
      outputPath: '/out/redo-card-new.heic',
      status: QueueItemStatus.pending,
      redoPending: true,
      redoResultPath: '/out/redo-card-old.heic',
      completedTarget: OutputTarget.appleHeic,
      completedMotionPhotoMode: MotionPhotoMode.still,
      motionPhoto: const MotionPhotoSummary(
        kind: 'oppoLivePhoto',
        stillBytes: 100,
        videoBytes: 100,
        streamCount: 2,
      ),
    )..publishedOutputPaths.add('/out/redo-card-old.heic');
    var outputActionTaps = 0;
    var retryTaps = 0;
    var sendOriginalTaps = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 480,
            child: MobileQueueCard(
              item: item,
              isSelected: false,
              onTap: () {},
              onDetails: () {},
              onOutputActions: () => outputActionTaps++,
              onSendOriginal: () => sendOriginalTaps++,
              onRetry: () => retryTaps++,
              onRemove: () {},
              onMotionModeChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('成品操作'), findsOneWidget);
    expect(find.text('重新转换'), findsOneWidget);
    expect(find.text('局域网发送原文件'), findsOneWidget);
    await tester.tap(find.text('局域网发送原文件'));
    await tester.pumpAndSettle();
    expect(sendOriginalTaps, 1);

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新转换'));
    await tester.pumpAndSettle();
    expect(retryTaps, 1);

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('成品操作'));
    await tester.pumpAndSettle();
    expect(outputActionTaps, 1);
  });

  for (final language in AppLanguage.values) {
    for (final width in [320.0, 360.0, 384.0, 600.0]) {
      for (final scale in [1.0, 2.0]) {
        for (final mode in MotionPhotoMode.values) {
          testWidgets(
            '${language.name} motion card $width px ${scale}x ${mode.name}',
            (tester) async {
              setUiLanguage(language);
              addTearDown(() => setUiLanguage(AppLanguage.chinese));
              tester.view.physicalSize = Size(width, 1600);
              tester.view.devicePixelRatio = 1;
              addTearDown(tester.view.resetPhysicalSize);
              addTearDown(tester.view.resetDevicePixelRatio);
              final item = QueueItem(
                id: 'motion-layout',
                inputPath: '/missing/IMG20261014221712345.jpg',
                outputPath: '/missing/IMG20261014221712345.heic',
                hdrKind: 'uhdr',
                motionPhotoMode: mode,
                motionPhoto: const MotionPhotoSummary(
                  kind: 'oppoLivePhoto',
                  stillBytes: 100,
                  videoBytes: 100,
                  streamCount: 2,
                  videoWidth: 1728,
                  videoHeight: 1296,
                ),
              );
              MotionPhotoMode? selected;
              await tester.pumpWidget(
                MaterialApp(
                  home: Scaffold(
                    body: MediaQuery(
                      data: MediaQueryData(
                        size: Size(width, 1600),
                        textScaler: TextScaler.linear(scale),
                      ),
                      child: StatefulBuilder(
                        builder: (context, setState) => ListView(
                          // Keep the anchor away from screen edges so popup
                          // repositioning cannot be hidden by viewport clamping.
                          padding: const EdgeInsets.fromLTRB(12, 400, 12, 12),
                          children: [
                            MobileQueueCard(
                              item: item,
                              isSelected: true,
                              onTap: () {},
                              onRetry: () {},
                              onRemove: () {},
                              onMotionModeChanged: (value) => setState(() {
                                selected = value;
                                if (value != null) item.motionPhotoMode = value;
                              }),
                            ),
                            const SizedBox(
                              key: ValueKey('following-item'),
                              height: 20,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pump();
              expect(tester.takeException(), isNull);
              expect(find.textContaining('1728'), findsNothing);
              final dual = find.textContaining(
                language == AppLanguage.chinese ? '双码流' : 'Dual stream',
              );
              expect(dual, findsOneWidget);
              final menu = find.byWidgetPredicate(
                (widget) => widget is PopupMenuButton<MotionPhotoMode>,
              );
              final cardRect = tester.getRect(find.byType(MobileQueueCard));
              final menuRect = tester.getRect(menu);
              if (scale == 2 && width == 320) {
                final thumbnail = tester.getRect(
                  find.byType(QueuePhotoThumbnail),
                );
                expect(menuRect.top, greaterThanOrEqualTo(thumbnail.bottom));
                expect(menuRect.width, greaterThan(width / 2));
              }
              final nextRect = tester.getRect(
                find.byKey(const ValueKey('following-item')),
              );
              final dualRect = tester.getRect(dual);
              Rect? popupRect;
              // Actually rebuild after each choice, not just check the callback.
              // A valid, non-overflowing layout can still move the entire queue.
              for (final next in [...MotionPhotoMode.values, mode]) {
                await tester.ensureVisible(menu);
                await tester.tap(menu);
                await tester.pumpAndSettle();
                expect(tester.takeException(), isNull);
                final firstOption = find
                    .byWidgetPredicate(
                      (widget) => widget is PopupMenuItem<MotionPhotoMode>,
                    )
                    .first;
                popupRect ??= tester.getRect(firstOption);
                expect(
                  tester.getRect(firstOption),
                  popupRect,
                  reason:
                      'Popup must open at the same position for every selection',
                );
                await tester.tap(
                  find.byWidgetPredicate(
                    (w) =>
                        w is PopupMenuItem<MotionPhotoMode> && w.value == next,
                  ),
                );
                await tester.pumpAndSettle();
                expect(selected, next);
                expect(item.motionPhotoMode, next);
                expect(tester.takeException(), isNull);
                expect(
                  tester.getRect(find.byType(MobileQueueCard)),
                  cardRect,
                  reason: 'Card must not resize when choosing ${next.name}',
                );
                expect(
                  tester.getRect(menu),
                  menuRect,
                  reason: 'Mode button must not resize or move',
                );
                expect(tester.getRect(dual), dualRect);
                expect(
                  tester.getRect(find.byKey(const ValueKey('following-item'))),
                  nextRect,
                  reason: 'Following queue items must not move',
                );
              }
              await tester.pumpWidget(const SizedBox());
            },
          );
        }
      }
    }
  }
}
