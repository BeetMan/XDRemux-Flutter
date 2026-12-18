import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/import_probe.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/widgets/queue_photo_labels.dart';

void main() {
  setUp(CheckpointService.resetForTesting);

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 100),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  test('Styles 3 selection survives reloading conversion settings', () async {
    SharedPreferences.setMockInitialValues({});
    final config = ConversionConfig(
      outputMode: OutputMode.apple,
      applePhotographicStyles: true,
      applePhotographicStyles3: true,
    );
    await XdRemuxService.saveConfig(config);
    expect(
      (await XdRemuxService.loadConfig()).applePhotographicStyles3,
      isTrue,
    );
    config.applePhotographicStyles3 = false;
    await XdRemuxService.saveConfig(config);
    expect(
      (await XdRemuxService.loadConfig()).applePhotographicStyles3,
      isFalse,
    );
  });

  test('Only verified pairs bypass the existing-still filter', () {
    for (final found in [true, false]) {
      final probe = ImportProbeResult(
        isIsoOutput: true,
        isRequestedOutput: true,
        classification: const {},
        huaweiReport: const {},
        appleLiveDiscovery: {'found': found, 'moviePath': 'image.mov'},
      );
      expect(probe.isExistingStill, !found);
    }
  });

  testWidgets(
    'Source badges stay independent of output and hide video dimensions',
    (tester) async {
      for (final entry in {
        'sdr': 'SDR JPEG',
        'iso': 'ISO HDR HEIC',
        'lhdr': 'ProXDR LHDR',
        'uhdr': 'ProXDR UHDR',
        'uhdr-jpeg': 'Ultra HDR JPEG',
        'apple': 'Apple HDR',
      }.entries) {
        final jpeg = ['sdr', 'uhdr-jpeg'].contains(entry.key);
        final item = QueueItem(
          id: 'a',
          inputPath: jpeg ? 'a.jpg' : 'a.heic',
          outputPath: 'out.jpg',
          hdrKind: entry.key,
          sourceStyles: 3,
          captureModeFolderName: '人像',
          sourcePortrait: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: QueueSourceLabels(item: item)),
          ),
        );
        expect(find.text(entry.value), findsOneWidget);
        expect(find.text('人像'), findsOneWidget);
        expect(find.text('摄影风格 3'), findsOneWidget);
        expect(find.text('摄影风格 2'), findsNothing);
      }
    },
  );

  const dir = '../../../test-media/p0-2-verify';
  final photo = File('$dir/IMG_3715.HEIC').absolute;
  final video = File('$dir/IMG_3715.mov').absolute;
  for (final preserve in [false, true]) {
    testWidgets(
      'Styled Apple pair enters queue and exports ${preserve ? 'Apple Live Photo' : 'Google JPEG'}',
      (tester) async {
        final temp = (await tester.runAsync(
          () => Directory.systemTemp.createTemp('xdremux-pair-'),
        ))!;
        SharedPreferences.setMockInitialValues({
          'outputDirectory': temp.path,
          'outputMode': 'apple',
          'skipExisting': true,
          'applePhotographicStyles': preserve,
          'livePhotoBundle': false,
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => temp.path,
            );
        try {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(1200, 900);
          addTearDown(tester.view.reset);
          await tester.pumpWidget(const XdRemuxApp());
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
          final drop = tester.widget<DragTarget<List<String>>>(
            find.byType(DragTarget<List<String>>),
          );
          final menu = find.byType(PopupMenuButton<AppleLivePhotoMode>);
          await tester.runAsync(() async {
            drop.onAcceptWithDetails!(
              DragTargetDetails(
                data: [photo.path, if (!preserve) video.path],
                offset: Offset.zero,
              ),
            );
            for (var i = 0; i < 80 && !tester.any(menu); i++) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump();
            }
          });
          await tester.pumpAndSettle();
          expect(find.text('ISO HDR HEIC'), findsOneWidget);
          expect(find.text('摄影风格 2'), findsOneWidget);
          expect(find.text('Apple 实况'), findsOneWidget);
          final item = tester
              .widget<QueueOutputRow>(find.byType(QueueOutputRow))
              .item;
          if (!preserve) {
            expect(find.byTooltip('照片详情'), findsOneWidget);
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = const Size(480, 760);
            addTearDown(tester.view.reset);
            await tester.pumpAndSettle();
            expect(find.byType(MobileQueueCard), findsOneWidget);
            final detailsButton = find.descendant(
              of: find.byType(MobileQueueCard),
              matching: find.byTooltip('照片详情'),
            );
            await tester.tap(detailsButton);
            await tester.pumpAndSettle();
            final sheet = find.byType(PhotoDetailsContent);
            expect(tester.widget<PhotoDetailsContent>(sheet).item, same(item));
            Navigator.of(tester.element(sheet)).pop();
            await tester.pumpAndSettle();
            tester.view.reset();
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = const Size(1200, 900);
            await tester.pumpAndSettle();
            expect(find.byTooltip('照片详情'), findsOneWidget);
          }
          // The intake snackbar overlaps the card's bottom row while it is
          // visible; dismiss it before driving the mode popup. When only the
          // still was dropped, sibling discovery pairs the MOV asynchronously
          // and the mode entry refuses edits until the pair is confirmed.
          ScaffoldMessenger.of(
            tester.element(find.byType(Scaffold).first),
          ).hideCurrentSnackBar();
          for (var i = 0; i < 100 && !item.hasAppleLivePair; i++) {
            await pumpReal(tester);
          }
          expect(item.hasAppleLivePair, isTrue);
          // A plan-refusal dialog holds the intake open until acknowledged.
          for (var i = 0; i < 50; i++) {
            if (tester.any(find.text('知道了'))) {
              await tester.tap(find.text('知道了'));
              await tester.pump();
            }
            await pumpReal(tester);
            final state = tester.state<HomePageState>(find.byType(HomePage));
            if (state.queueIntakeCount == 0) break;
          }
          final probeState = tester.state<HomePageState>(find.byType(HomePage));
          debugPrint(
            '[test] after intake: status=${item.status} '
            'admission=${item.admissionIssue?.kind} error=${item.errorMessage} '
            'intakes=${probeState.queueIntakeCount}',
          );
          await tester.pumpAndSettle();
          expect(item.appleLivePhotoMode, AppleLivePhotoMode.appleLivePhoto);
          expect(item.appleLivePhotoModeOverride, isNull);
          for (final mode in [
            AppleLivePhotoMode.googleHeic,
            AppleLivePhotoMode.stillOnly,
            if (preserve)
              AppleLivePhotoMode.appleLivePhoto
            else
              AppleLivePhotoMode.googleJpeg,
          ]) {
            // B2 contract: the production mode-change entry is the same one
            // the popup's onSelected calls; driving it by stable item ID also
            // covers the checkpoint/admission synchronization it performs.
            final state = tester.state<HomePageState>(find.byType(HomePage));
            for (var i = 0; i < 50 && !state.canEditQueue; i++) {
              await pumpReal(tester);
            }
            final applied = state.setAppleLivePhotoModeForItem(item.id, mode);
            if (!applied) {
              debugPrint(
                '[test] mode $mode refused: canEdit=${state.canEditQueue} '
                'intakes=${state.queueIntakeCount} imports=${state.transferImportCount} '
                'processing=${state.isProcessing} active=${state.activeConversionCount} '
                'pair=${item.hasAppleLivePair} status=${item.status}',
              );
            }
            expect(
              applied,
              isTrue,
              reason: 'mode $mode must apply to the queued item',
            );
            await tester.pumpAndSettle();
            expect(item.appleLivePhotoMode, mode);
            expect(
              item.appleLivePhotoModeOverride,
              AppleLivePhotoModeSelection.fromMode(mode),
            );
            expect(
              item.outputPath,
              endsWith(switch (mode) {
                AppleLivePhotoMode.googleHeic => '_MP.heic',
                AppleLivePhotoMode.googleJpeg => '_MP.jpg',
                _ => '_iso.heic',
              }),
            );
            expect(find.text('摄影风格 2'), findsOneWidget);
          }
          Future<void> convert() async {
            final state = tester.state<HomePageState>(find.byType(HomePage));
            final fab = tester
                .widgetList<FloatingActionButton>(
                  find.byType(FloatingActionButton),
                )
                .singleWhere((b) => b.heroTag == 'duo-primary-action');
            debugPrint(
              '[test] convert: fabEnabled=${fab.onPressed != null} '
              'canEdit=${state.canEditQueue} intakes=${state.queueIntakeCount} '
              'imports=${state.transferImportCount} processing=${state.isProcessing} '
              'active=${state.activeConversionCount} status=${item.status} '
              'admissionBusy=${item.admissionCheckInProgress}',
            );
            state.startBatchConversion();
            // Staged outputs finish cleanup before completion metadata is recorded.
            for (var i = 0;
                i < 900 && (!item.status.isTerminal || item.finishedAt == null);
                i++) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump(const Duration(milliseconds: 100));
              // An explicit redo is an overwrite request: confirm it in the
              // preflight dialog so the round can start.
              final confirm = find.text('继续转换');
              if (tester.any(confirm)) {
                await tester.tap(confirm);
                await tester.pump();
              }
            }
          }

          // An explicit redo starts from a terminal state, so convert()'s
          // not-terminal wait would exit before the round even begins. Wait
          // for a fresh completion instead, confirming the overwrite prompt.
          Future<void> awaitRedo(DateTime? previousFinish) async {
            final state = tester.state<HomePageState>(find.byType(HomePage));
            state.reconvertQueueItem(item.id);
            var iterations = 0;
            for (var i = 0;
                i < 900 &&
                !(item.status.isTerminal &&
                    item.finishedAt != previousFinish);
                i++) {
              iterations = i;
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump(const Duration(milliseconds: 100));
              final confirm = find.text('继续转换');
              if (tester.any(confirm)) {
                await tester.tap(confirm);
                await tester.pump();
              }
            }
            debugPrint(
              '[test] awaitRedo exit: iterations=$iterations '
              'status=${item.status} redoPending=${item.redoPending} '
              'finished=${item.finishedAt} prev=$previousFinish '
              'processing=${state.isProcessing} active=${state.activeConversionCount} '
              'error=${item.errorMessage}',
            );
          }

          await tester.runAsync(() async {
            await convert();
            expect(
              item.status,
              QueueItemStatus.converted,
              reason: item.errorMessage,
            );
            expect(
              item.completedTarget,
              preserve ? OutputTarget.appleHeic : OutputTarget.hdrJpeg,
            );
            if (preserve) {
              expect(XdRemuxFFI.verifyStylesOutput(item.outputPath), isTrue);
              expect(
                XdRemuxFFI.livePhotoPairValid(
                  item.outputPath,
                  item.outputPath.replaceFirst('.heic', '.mov'),
                ),
                isTrue,
              );
            } else {
              expect(
                XdRemuxFFI.verifyGoogleMotionPhotoOutput(
                  item.outputPath,
                  'google-jpeg',
                ),
                isTrue,
              );
            }
            final firstFinished = item.finishedAt;
            expect(firstFinished, isNotNull);
            await tester.pump(const Duration(milliseconds: 400));
            await awaitRedo(firstFinished);
            expect(
              item.status,
              QueueItemStatus.converted,
              reason: item.errorMessage,
            );
            // A vacuous redo tap cannot satisfy this: the item must have
            // executed again, not merely stayed converted.
            expect(item.redoPending, isFalse);
            expect(item.finishedAt, isNot(equals(firstFinished)));
            if (preserve) {
              // A different pair with the same filenames still validates internally.
              final still = File(item.outputPath);
              final movie = File(item.outputPath.replaceFirst('.heic', '.mov'));
              final mov = latin1.decode(await movie.readAsBytes());
              final heic = latin1.decode(await still.readAsBytes());
              final id = RegExp(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
                  .allMatches(mov)
                  .map((m) => m.group(0)!)
                  .firstWhere(heic.contains);
              const other = '12345678-1234-1234-1234-123456789ABC';
              await movie.writeAsBytes(latin1.encode(mov.replaceAll(id, other)));
              await still.writeAsBytes(latin1.encode(heic.replaceAll(id, other)));
              expect(XdRemuxFFI.livePhotoPairValid(still.path, movie.path), isTrue);
              final secondFinished = item.finishedAt;
              await tester.pump(const Duration(milliseconds: 400));
              await awaitRedo(secondFinished);
              // The explicit redo is an overwrite request: instead of
              // trusting the corrupted pair it re-exports and repairs it.
              expect(
                item.status,
                QueueItemStatus.converted,
                reason: item.errorMessage,
              );
              expect(XdRemuxFFI.livePhotoPairValid(still.path, movie.path), isTrue);
              // Redo must have re-exported from the source pair: the forged
              // identifier survives only if the corrupted bytes were kept.
              final repaired = latin1.decode(await movie.readAsBytes());
              expect(repaired.contains(other), isFalse);
            }
          });
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() => temp.delete(recursive: true));
        }
      },
      skip: !photo.existsSync() || !video.existsSync(),
    );
  }
}
