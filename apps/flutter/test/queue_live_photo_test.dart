import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/import_probe.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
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
          final menu = find.byType(ColorOsDropdown<AppleLivePhotoMode>);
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
            final sheet = find.byType(PhotoDetailsSession);
            expect(tester.widget<PhotoDetailsSession>(sheet).itemId, item.id);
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
            if (!applied) {}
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
          Future<void> runRound({DateTime? redoAfter}) async {
            final state = tester.state<HomePageState>(find.byType(HomePage));
            final previous = state.lastCompletedRound;
            expect(state.canEditQueue, isTrue);
            if (redoAfter == null) {
              state.startBatchConversion();
            } else {
              state.reconvertQueueItem(item.id);
            }
            for (var i = 0; i < 900; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await tester.pump(const Duration(milliseconds: 100));
              final confirm = find.text('继续转换');
              if (tester.any(confirm)) {
                await tester.tap(confirm);
                await tester.pump();
              }
              // The item finishes before the scheduler releases the queue.
              if (state.canEditQueue &&
                  state.lastCompletedRound != null &&
                  state.lastCompletedRound != previous &&
                  item.status.isTerminal &&
                  item.finishedAt != null &&
                  item.finishedAt != redoAfter) {
                return;
              }
            }
            fail('Live Photo round did not finish: ${item.status}');
          }

          await tester.runAsync(() async {
            await runRound();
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
            await runRound(redoAfter: firstFinished!);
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
              final id =
                  RegExp(
                        r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}',
                      )
                      .allMatches(mov)
                      .map((m) => m.group(0)!)
                      .firstWhere(heic.contains);
              const other = '12345678-1234-1234-1234-123456789ABC';
              await movie.writeAsBytes(
                latin1.encode(mov.replaceAll(id, other)),
              );
              await still.writeAsBytes(
                latin1.encode(heic.replaceAll(id, other)),
              );
              expect(
                XdRemuxFFI.livePhotoPairValid(still.path, movie.path),
                isTrue,
              );
              final secondFinished = item.finishedAt;
              await tester.pump(const Duration(milliseconds: 400));
              await runRound(redoAfter: secondFinished!);
              // The explicit redo is an overwrite request: instead of
              // trusting the corrupted pair it re-exports and repairs it.
              expect(
                item.status,
                QueueItemStatus.converted,
                reason: item.errorMessage,
              );
              expect(
                XdRemuxFFI.livePhotoPairValid(still.path, movie.path),
                isTrue,
              );
              // Redo must have re-exported from the source pair: the forged
              // identifier survives only if the corrupted bytes were kept.
              final repaired = latin1.decode(await movie.readAsBytes());
              expect(repaired.contains(other), isFalse);
            }
          });
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          // Checkpoint callbacks run on the widget clock, file I/O on real time.
          var drained = false;
          final pending = CheckpointService.pendingWritesForTesting
              .whenComplete(() => drained = true);
          for (var i = 0; i < 100 && !drained; i++) {
            await pumpReal(tester);
          }
          expect(drained, isTrue, reason: 'checkpoint writes still pending');
          await pending;
          await tester.runAsync(() => temp.delete(recursive: true));
        }
      },
      skip: !photo.existsSync() || !video.existsSync(),
    );
  }

  group('U1 .pvt bundle queue recovery and overwrite', () {
    const sampleDir = '../../../test-media/p0-2-verify';
    final sampleStill = File('$sampleDir/IMG_3715.HEIC').absolute;
    final sampleMovie = File('$sampleDir/IMG_3715.mov').absolute;
    final sampleBundlePlist = File(
      '$sampleDir/out/IMG_3715_iso.pvt/metadata.plist',
    ).absolute;
    final coreOk = () {
      try {
        XdRemuxFFI.version();
        return true;
      } catch (_) {
        return false;
      }
    }();
    final bool runnable =
        coreOk && sampleStill.existsSync() && sampleMovie.existsSync() && sampleBundlePlist.existsSync();

    late Directory temp;
    setUp(() {
      CheckpointService.resetForTesting();
      temp = Directory.systemTemp.createTempSync('xdremux-u1-queue-');
    });
    tearDown(() async {
      CheckpointService.resetForTesting();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    Future<void> pumpReal(WidgetTester tester, [int ms = 120]) async {
      await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
      await tester.pump();
    }

    /// Deterministically poll a state condition until it holds or the bounded
    /// timeout is reached. A fixed pump that ends before the background work
    /// does is avoided: the condition (idle / terminal) is re-checked every
    /// pump.
    Future<void> waitUntil(
      WidgetTester tester,
      bool Function() condition, {
      required Duration timeout,
    }) async {
      var remaining = timeout.inMilliseconds ~/ 100;
      while (!condition() && remaining > 0) {
        await pumpReal(tester, 100);
        remaining--;
      }
      expect(condition(), isTrue, reason: 'timed out waiting for queue condition');
    }

    Future<HomePageState> pumpApp(WidgetTester tester, {bool expectHome = true}) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => temp.path,
          );
      await tester.pumpWidget(const XdRemuxApp());
      for (var i = 0; i < 40; i++) {
        await pumpReal(tester, 100);
        if (find.byType(HomePage).evaluate().isNotEmpty) break;
      }
      if (!expectHome) return tester.state<HomePageState>(find.byType(HomePage));
      for (var i = 0; i < 20; i++) {
        await pumpReal(tester, 80);
      }
      return tester.state<HomePageState>(find.byType(HomePage));
    }

    Future<void> unmount(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpReal(tester, 100);
      CheckpointService.resetForTesting();
    }

    Future<void> writeCheckpoint(List<QueueItem> items) async {
      final cp = Checkpoint(
        header: CheckpointHeader(
          configHash: '',
          totalJobs: items.length,
          startedAt: DateTime.now(),
          appVersion: 'u1-test',
        ),
        items: CheckpointService.createItemsFromQueue(items),
      );
      File('${temp.path}/xdremux_checkpoint.jsonl')
          .writeAsStringSync(cp.toJsonl());
    }

    Future<HomePageState> restoreViaDialog(WidgetTester tester, List<QueueItem> items) async {
      await writeCheckpoint(items);
      final state = await pumpApp(tester);
      for (var i = 0; i < 80 && !tester.any(find.text('恢复')); i++) {
        await pumpReal(tester, 100);
      }
      expect(find.text('恢复'), findsWidgets, reason: 'resume dialog must appear');
      await tester.tap(find.text('恢复').last);
      await tester.pump();
      for (var i = 0; i < 120; i++) {
        await pumpReal(tester, 100);
        final ids = state.queueItems.map((e) => e.id).toSet();
        if (ids.containsAll(items.map((e) => e.id)) &&
            state.queueItems.length == items.length &&
            state.queueItems.every((e) => !e.admissionCheckInProgress)) {
          break;
        }
      }
      for (var i = 0; i < 20; i++) {
        await pumpReal(tester, 100);
      }
      return state;
    }

    String plannedBundledStill(ConversionConfig config, String inputPath, String movPath, String id) {
      final seed = QueueItem(
        id: id,
        inputPath: inputPath,
        outputPath: '',
        appleLiveMoviePath: movPath,
        status: QueueItemStatus.pending,
      )..appleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
      final plan = buildPhotoItemPlan(
        seed,
        config,
        preserveTerminalOutput: false,
      );
      return livePhotoBundledPath(plan.outputPath);
    }

    for (final mode in ['valid', 'truncated', 'version2']) {
      testWidgets(
        'checkpoint recovery of .pvt ($mode) verifies metadata.plist and pairing via real FFI',
        (tester) async {
          final outDir = Directory('${temp.path}/out')..createSync(recursive: true);
          SharedPreferences.setMockInitialValues({
            'outputDirectory': outDir.path,
            'outputMode': 'apple',
            'outputContainer': 'heic',
            'skipExisting': true,
            'livePhotoBundle': true,
          });
          var state = await pumpApp(tester);
          final inDir = Directory('${temp.path}/in_$mode')..createSync(recursive: true);
          final inStill = '${inDir.path}/photo.heic';
          final inMov = '${inDir.path}/photo.mov';
          sampleStill.copySync(inStill);
          sampleMovie.copySync(inMov);

          final bStill = plannedBundledStill(state.conversionConfig, inStill, inMov, 'target');
          final bDir = livePhotoBundleDir(bStill)!;
          final bMov = livePhotoMoviePath(bStill);
          Directory(bDir).createSync(recursive: true);
          File(inStill).copySync(bStill);
          File(inMov).copySync(bMov);
          final origPlist = sampleBundlePlist.readAsBytesSync();
          var plistBytes = origPlist;
          if (mode == 'truncated') {
            final xml = utf8.decode(origPlist);
            final cut = xml.indexOf('</key>') + '</key>'.length;
            plistBytes = origPlist.sublist(0, cut);
          } else if (mode == 'version2') {
            plistBytes = utf8.encode(
              utf8.decode(origPlist).replaceAll('<string>1</string>', '<string>2</string>'),
            );
          }
          File('$bDir/metadata.plist').writeAsBytesSync(plistBytes);
          expect(XdRemuxFFI.livePhotoPairValid(bStill, bMov), isTrue);
          expect(XdRemuxFFI.livePhotoBundleValid(bDir), mode == 'valid');

          final item = QueueItem(
            id: 'target',
            inputPath: inStill,
            outputPath: bStill,
            status: QueueItemStatus.converted,
            appleLiveMoviePath: inMov,
            publishedOutputPaths: [bDir, bStill, bMov, '$bDir/metadata.plist'],
          )..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
          final pendingInput = '${inDir.path}/pending.heic';
          File(pendingInput).writeAsBytesSync([1, 2, 3]);
          final other = QueueItem(
            id: 'other-pending',
            inputPath: pendingInput,
            outputPath: '${outDir.path}/pending.heic',
            status: QueueItemStatus.pending,
          );

          await unmount(tester);
          state = await restoreViaDialog(tester, [item, other]);
          final restored = state.queueItems.firstWhere((e) => e.id == 'target');
          if (mode == 'valid') {
            expect(restored.status, QueueItemStatus.converted, reason: restored.errorMessage);
            expect(restored.outputPath, bStill);
          } else {
            expect(restored.status, QueueItemStatus.failed);
            expect(
              restored.errorMessage ?? '',
              anyOf(contains('重新转换'), contains('convert again')),
            );
            expect(restored.inputPath, inStill, reason: 'input preserved');
            expect(
              File('$bDir/metadata.plist').readAsBytesSync(),
              plistBytes,
              reason: 'never auto-repaired',
            );
            // Still not accepted as a reusable / valid bundle.
            expect(XdRemuxFFI.livePhotoBundleValid(bDir), isFalse);
          }
        },
        skip: !runnable,
      );
    }

    testWidgets(
      'corrupt .pvt rerun requires overwrite confirmation; cancel keeps bytes, confirm re-converts valid bundle',
      (tester) async {
        final outDir = Directory('${temp.path}/out')..createSync(recursive: true);
        SharedPreferences.setMockInitialValues({
          'outputDirectory': outDir.path,
          'outputMode': 'apple',
          'outputContainer': 'heic',
          'skipExisting': true,
          'livePhotoBundle': true,
        });
        var state = await pumpApp(tester);
        final inDir = Directory('${temp.path}/in_rerun')..createSync(recursive: true);
        final inStill = '${inDir.path}/rerun.heic';
        final inMov = '${inDir.path}/rerun.mov';
        sampleStill.copySync(inStill);
        sampleMovie.copySync(inMov);

        final bStill = plannedBundledStill(state.conversionConfig, inStill, inMov, 'rerun-target');
        final bDir = livePhotoBundleDir(bStill)!;
        final bMov = livePhotoMoviePath(bStill);
        Directory(bDir).createSync(recursive: true);
        File(inStill).copySync(bStill);
        File(inMov).copySync(bMov);
        final corruptBytes = utf8.encode(
          utf8.decode(sampleBundlePlist.readAsBytesSync())
              .replaceAll('<string>1</string>', '<string>2</string>'),
        );
        File('$bDir/metadata.plist').writeAsBytesSync(corruptBytes);
        expect(XdRemuxFFI.livePhotoBundleValid(bDir), isFalse);

        final item = QueueItem(
          id: 'rerun-target',
          inputPath: inStill,
          outputPath: bStill,
          status: QueueItemStatus.converted,
          appleLiveMoviePath: inMov,
          publishedOutputPaths: [bDir, bStill, bMov, '$bDir/metadata.plist'],
        )..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
        final pendingInput = '${inDir.path}/pending2.heic';
        File(pendingInput).writeAsBytesSync([9, 9]);
        final other = QueueItem(
          id: 'other2',
          inputPath: pendingInput,
          outputPath: '${outDir.path}/pending2.heic',
          status: QueueItemStatus.pending,
        );

        await unmount(tester);
        state = await restoreViaDialog(tester, [item, other]);
        expect(state.queueItems.firstWhere((e) => e.id == 'rerun-target').status, QueueItemStatus.failed);

        // Wait for admission/refresh to settle before starting an explicit rerun.
        await waitUntil(
          tester,
          () =>
              !state.isProcessing &&
              state.queueIntakeCount == 0 &&
              state.queueItems.every((e) => !e.admissionCheckInProgress),
          timeout: const Duration(seconds: 30),
        );
        // First rerun: user cancels replacement.
        state.reconvertQueueItem('rerun-target');
        var dialogFound = false;
        for (var i = 0; i < 100; i++) {
          await pumpReal(tester, 100);
          if (tester.any(find.byKey(const Key('preflight-dialog')))) {
            dialogFound = true;
            break;
          }
          if (state.isProcessing) break;
        }
        final it0 = state.queueItems.firstWhere((e) => e.id == 'rerun-target');
        expect(
          dialogFound,
          isTrue,
          reason: 'preflight dialog must open; isProcessing=${state.isProcessing} '
              'intake=${state.queueIntakeCount} status=${it0.status} out=${it0.outputPath} '
              'err=${it0.errorMessage} texts=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).where((s) => s != null && s.contains('失败') || s != null && s.contains('无法')).toList()}',
        );
        final overwriteWarnings = find.textContaining('将覆盖已有输出');
        expect(overwriteWarnings, findsWidgets);
        expect(find.text('取消'), findsWidgets);
        await tester.tap(find.text('取消').last);
        await tester.pump();
        // Wait for the cancelled rerun's background admission/refresh to drain
        // before asserting the preserved bytes and terminal status.
        await waitUntil(
          tester,
          () =>
              !state.isProcessing &&
              state.queueIntakeCount == 0 &&
              state.queueItems.every((e) => !e.admissionCheckInProgress),
          timeout: const Duration(seconds: 30),
        );
        expect(File('$bDir/metadata.plist').readAsBytesSync(), corruptBytes);
        expect(
          state.queueItems.firstWhere((e) => e.id == 'rerun-target').status,
          isNot(QueueItemStatus.converted),
        );

        // Second rerun: confirm and convert to a fresh valid bundle.
        state.reconvertQueueItem('rerun-target');
        dialogFound = false;
        for (var i = 0; i < 100; i++) {
          await pumpReal(tester, 100);
          if (tester.any(find.byKey(const Key('preflight-dialog')))) {
            dialogFound = true;
            break;
          }
        }
        expect(dialogFound, isTrue);
        final dialog = find.byKey(const Key('preflight-dialog')).last;
        final continueBtn = find.descendant(of: dialog, matching: find.byKey(const Key('preflight-confirm')));
        expect(continueBtn, findsOneWidget);
        await tester.tap(continueBtn);
        await tester.pump();
        // Poll the execution round until the item reaches a terminal state and
        // the queue is idle (bounded by the test timeout) before reading the
        // final bundle.
        var started = false;
        var reachedTerminal = false;
        for (var i = 0; i < 300; i++) {
          await pumpReal(tester, 100);
          if (state.isProcessing) started = true;
          final it = state.queueItems.firstWhere((e) => e.id == 'rerun-target');
          if (started && !state.isProcessing && it.status.isTerminal) {
            reachedTerminal = true;
            break;
          }
        }
        expect(reachedTerminal, isTrue, reason: 'rerun round did not finish');
        final done = state.queueItems.firstWhere((e) => e.id == 'rerun-target');
        expect(done.status, QueueItemStatus.converted, reason: done.errorMessage ?? 'rerun failed');
        final newBundle = livePhotoBundleDir(done.outputPath);
        expect(newBundle, isNotNull);
        expect(XdRemuxFFI.livePhotoBundleValid(newBundle!), isTrue);
        final plistXml = File('$newBundle/metadata.plist').readAsStringSync();
        expect(plistXml, contains('<string>1</string>'));
      },
      skip: !runnable,
      timeout: const Timeout(Duration(minutes: 4)),
    );

    testWidgets(
      'shared output directory: same-name other task cannot silently overwrite published .pvt',
      (tester) async {
        final outDir = Directory('${temp.path}/shared_out')..createSync(recursive: true);
        SharedPreferences.setMockInitialValues({
          'outputDirectory': outDir.path,
          'outputMode': 'apple',
          'outputContainer': 'heic',
          'skipExisting': true,
          'livePhotoBundle': true,
        });
        final state0 = await pumpApp(tester);
        final config = state0.conversionConfig;
        final in1 = Directory('${temp.path}/in1')..createSync(recursive: true);
        final in2 = Directory('${temp.path}/in2')..createSync(recursive: true);
        final s1 = '${in1.path}/same.heic';
        final m1 = '${in1.path}/same.mov';
        final s2 = '${in2.path}/same.heic';
        final m2 = '${in2.path}/same.mov';
        for (final p in [s1, s2]) {
          sampleStill.copySync(p);
        }
        for (final p in [m1, m2]) {
          sampleMovie.copySync(p);
        }
        final bStillA = plannedBundledStill(config, s1, m1, 'owner-a');
        final bStillB = plannedBundledStill(config, s2, m2, 'intruder-b');
        expect(bStillA, bStillB, reason: 'same filename maps to same shared target');

        final bDir = livePhotoBundleDir(bStillA)!;
        final bMov = livePhotoMoviePath(bStillA);
        Directory(bDir).createSync(recursive: true);
        sampleStill.copySync(bStillA);
        sampleMovie.copySync(bMov);
        final plistFile = File('$bDir/metadata.plist')
          ..writeAsBytesSync(sampleBundlePlist.readAsBytesSync());
        final stillBefore = File(bStillA).readAsBytesSync();
        final plistBefore = plistFile.readAsBytesSync();

        final owner = QueueItem(
          id: 'owner-a',
          inputPath: s1,
          outputPath: bStillA,
          status: QueueItemStatus.converted,
          appleLiveMoviePath: m1,
          publishedOutputPaths: [bDir, bStillA, bMov, '$bDir/metadata.plist'],
        )..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
        final intruder = QueueItem(
          id: 'intruder-b',
          inputPath: s2,
          outputPath: livePhotoFlatPath(bStillB),
          status: QueueItemStatus.failed,
          appleLiveMoviePath: m2,
        );

        await unmount(tester);
        final state = await restoreViaDialog(tester, [owner, intruder]);
        expect(state.queueItems.firstWhere((e) => e.id == 'owner-a').status, QueueItemStatus.converted);

        await waitUntil(
          tester,
          () =>
              !state.isProcessing &&
              state.queueIntakeCount == 0 &&
              state.queueItems.every((e) => !e.admissionCheckInProgress),
          timeout: const Duration(seconds: 30),
        );
        state.reconvertQueueItem('intruder-b');
        var dialogFound = false;
        for (var i = 0; i < 120; i++) {
          await pumpReal(tester, 100);
          if (tester.any(find.byKey(const Key('preflight-dialog')))) {
            dialogFound = true;
            break;
          }
          if (state.isProcessing) break;
        }
        expect(dialogFound, isTrue);
        // Dismiss without confirming overwrite (blocking dialog has 返回队列, warning has 取消).
        if (tester.any(find.text('取消'))) {
          await tester.tap(find.text('取消').last);
        } else {
          final dialog = find.byKey(const Key('preflight-dialog')).last;
          await tester.tap(find.descendant(of: dialog, matching: find.byKey(const Key('preflight-confirm'))).last);
        }
        // Wait for the intruder's background admission/refresh to drain before
        // asserting the owner's state and the original published bundle bytes.
        await waitUntil(
          tester,
          () =>
              !state.isProcessing &&
              state.queueIntakeCount == 0 &&
              state.queueItems
                  .firstWhere((e) => e.id == 'intruder-b')
                  .status
                  .isTerminal,
          timeout: const Duration(seconds: 30),
        );
        expect(File(bStillA).readAsBytesSync(), stillBefore);
        expect(plistFile.readAsBytesSync(), plistBefore);
        expect(XdRemuxFFI.livePhotoBundleValid(bDir), isTrue);
        expect(
          state.queueItems.firstWhere((e) => e.id == 'intruder-b').status,
          isNot(QueueItemStatus.converted),
        );
      },
      skip: !runnable,
    );
  });

}
