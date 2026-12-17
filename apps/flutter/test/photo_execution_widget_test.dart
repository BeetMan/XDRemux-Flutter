import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';

void main() {
  setUp(CheckpointService.resetForTesting);

  const sampleDir = '../../../test-media/p0-2-verify';
  final appleStill = File('$sampleDir/IMG_3715.HEIC').absolute;
  final appleMovie = File('$sampleDir/IMG_3715.mov').absolute;
  final oppoStill = File('$sampleDir/IMG20260807144352.heic').absolute;

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 100),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  Future<void> pumpApp(WidgetTester tester, Directory temp) async {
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
    for (var i = 0; i < 100; i++) {
      await pumpReal(tester);
      if (state.queueItems.length == expectedCount &&
          state.queueItems.every((item) => !item.admissionCheckInProgress)) {
        break;
      }
    }
    // A plan-refusal dialog holds the intake open until acknowledged.
    for (var i = 0; i < 50; i++) {
      if (tester.any(find.text('知道了'))) {
        await tester.tap(find.text('知道了'));
        await tester.pump();
      }
      await pumpReal(tester);
      if (homeState(tester).queueIntakeCount == 0) break;
    }
    await tester.pumpAndSettle();
    expect(state.queueItems, hasLength(expectedCount));
    for (final item in state.queueItems) {
      debugPrint(
        '[test] ${item.fileName}: status=${item.status} '
        'admission=${item.admissionIssue?.kind} error=${item.errorMessage} '
        'pair=${item.hasAppleLivePair}',
      );
    }
  }

  Future<void> confirmPreflightIfShown(WidgetTester tester) async {
    final dialog = find.byType(AlertDialog);
    if (!tester.any(dialog)) return;
    final confirm = find.descendant(
      of: dialog,
      matching: find.byType(FilledButton),
    );
    if (tester.any(confirm)) {
      await tester.tap(confirm);
      await tester.pump();
    }
  }

  Future<void> waitForTerminal(
    WidgetTester tester,
    bool Function() done, {
    int tenthsOfSecond = 900,
  }) async {
    for (var i = 0; i < tenthsOfSecond; i++) {
      await pumpReal(tester);
      await confirmPreflightIfShown(tester);
      if (done()) return;
    }
    fail('timed out waiting for conversion');
  }

  Map<String, QueueItem> byStem(HomePageState state) => {
    for (final item in state.queueItems) item.fileName: item,
  };

  testWidgets('preflight cancellation leaves queue state and output bytes untouched', (
    tester,
  ) async {
    if (!oppoStill.existsSync()) return;
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-preflight-cancel-'),
    ))!;
    SharedPreferences.setMockInitialValues({
      'outputDirectory': '${temp.path}/out',
      'outputMode': 'apple',
      'outputContainer': 'heic',
      'skipExisting': false,
      'maxConcurrentJobs': 1,
    });
    try {
      final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
      final input = File('${inputDir.path}/cancel.heic');
      await tester.runAsync(() => oppoStill.copy(input.path));
      await pumpApp(tester, temp);
      await dropFiles(tester, [input.path], 1);

      final state = homeState(tester);
      final item = state.queueItems.single;
      final outputDir = Directory('${temp.path}/out')..createSync(recursive: true);
      final existing = File('${outputDir.path}/cancel_iso.heic');
      await tester.runAsync(() => existing.writeAsBytes(const [9, 8, 7]));
      final beforeStatus = item.status;
      final beforeOutput = item.outputPath;
      final beforeOutputPlan = item.outputPlanStatus;
      final beforeRedo = item.redoPending;
      final beforeAdmission = item.admissionIssue;

      unawaited(state.startBatchConversion());
      for (var i = 0; i < 50 && !tester.any(find.byType(AlertDialog)); i++) {
        await pumpReal(tester);
      }
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('覆盖'), findsWidgets);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(item.status, beforeStatus);
      expect(item.outputPath, beforeOutput);
      expect(item.outputPlanStatus, beforeOutputPlan);
      expect(item.redoPending, beforeRedo);
      expect(item.admissionIssue, beforeAdmission);
      expect(item.startedAt, isNull);
      expect(state.lastCompletedRound, isNull);
      expect(existing.readAsBytesSync(), const [9, 8, 7]);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => temp.delete(recursive: true));
    }
  });

  testWidgets(
    'production scheduler converts only C, restores A/B, then batch finishes without touching C',
    (tester) async {
      if (!appleStill.existsSync() ||
          !appleMovie.existsSync() ||
          !oppoStill.existsSync()) {
        return;
      }
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-round-restart-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'jpegQuality': 95,
        'skipExisting': true,
        'maxConcurrentJobs': 1,
        'livePhotoBundle': true,
      });
      try {
        final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
        await tester.runAsync(() async {
          await oppoStill.copy('${inputDir.path}/a.heic');
          await oppoStill.copy('${inputDir.path}/b.heic');
          await appleStill.copy('${inputDir.path}/c.heic');
          await appleMovie.copy('${inputDir.path}/c.mov');
        });
        await pumpApp(tester, temp);
        await dropFiles(tester, [
          '${inputDir.path}/a.heic',
          '${inputDir.path}/b.heic',
          '${inputDir.path}/c.heic',
          '${inputDir.path}/c.mov',
        ], 3);

        var state = homeState(tester);
        var items = byStem(state);
        final a = items['a.heic']!;
        final b = items['b.heic']!;
        final c = items['c.heic']!;
        expect(c.hasAppleLivePair, isTrue);

        for (var i = 0; i < 50 && !state.canEditQueue; i++) {
          await pumpReal(tester);
        }
        expect(
          state.canEditQueue,
          isTrue,
          reason:
              'intakes=${state.queueIntakeCount} imports=${state.transferImportCount} '
              'processing=${state.isProcessing} active=${state.activeConversionCount}',
        );
        var bOptionsUpdated = false;
        for (var i = 0; i < 50 && !bOptionsUpdated; i++) {
          bOptionsUpdated = state.updatePhotoOptionsForItem(
            b.id,
            (options) => options.copyWith(
              outputTarget: OutputTarget.appleHeic,
              applePhotographicStyles: true,
              applePhotographicStyles3: true,
            ),
          );
          if (!bOptionsUpdated) await pumpReal(tester);
        }
        expect(bOptionsUpdated, isTrue);
        expect(
          state.updatePhotoOptionsForItem(
            c.id,
            (options) => options.copyWith(
              outputTarget: OutputTarget.hdrJpeg,
              jpegQuality: 90,
            ),
          ),
          isTrue,
        );
        expect(
          state.setAppleLivePhotoModeForItem(
            c.id,
            AppleLivePhotoMode.googleJpeg,
          ),
          isTrue,
        );
        for (var i = 0; i < 50; i++) {
          await pumpReal(tester);
          if (!c.admissionCheckInProgress && !b.admissionCheckInProgress) break;
        }

        unawaited(state.convertQueueItem(c.id));
        await waitForTerminal(
          tester,
          () => c.status.isTerminal && state.lastCompletedRound != null,
        );

        expect(c.status, QueueItemStatus.converted, reason: c.errorMessage);
        expect(a.status, QueueItemStatus.pending);
        expect(b.status, QueueItemStatus.pending);
        expect(File(c.outputPath).existsSync(), isTrue);
        expect(c.outputPath, endsWith('_MP.jpg'));
        expect(File('${temp.path}/out/a_iso.heic').existsSync(), isFalse);
        expect(File('${temp.path}/out/b_iso.heic').existsSync(), isFalse);

        final singleRound = state.lastCompletedRound;
        expect(singleRound, isNotNull);
        expect(singleRound!.itemIds, {c.id});
        expect(singleRound.stats.converted, 1);
        final cTask = singleRound.tasksById[c.id]!;
        expect(cTask.config.outputTarget, OutputTarget.hdrJpeg);
        expect(cTask.config.jpegQuality, 90);
        expect(cTask.plan.appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
        expect(cTask.plan.outputPath, c.outputPath);
        final cOutputBytes = await tester.runAsync(
          () => File(c.outputPath).readAsBytes(),
        );
        final checkpointFile = File('${temp.path}/xdremux_checkpoint.jsonl');
        for (var i = 0; i < 50 && !checkpointFile.existsSync(); i++) {
          await pumpReal(tester);
        }
        expect(checkpointFile.existsSync(), isTrue);

        // Restart the app in-place. The queue-shaped checkpoint must restore
        // unselected A/B while retaining C as a completed Google single file.
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpReal(tester, const Duration(milliseconds: 200));
        await tester.pumpWidget(const XdRemuxApp());
        for (var i = 0; i < 80 && !tester.any(find.text('恢复')); i++) {
          await pumpReal(tester);
        }
        expect(find.text('恢复'), findsOneWidget);
        await tester.tap(find.text('恢复'));
        await tester.pump();
        for (var i = 0; i < 100; i++) {
          await pumpReal(tester);
          if (homeState(tester).queueItems.length == 3 &&
              homeState(
                tester,
              ).queueItems.every((item) => !item.admissionCheckInProgress)) {
            break;
          }
        }
        await tester.pumpAndSettle();

        state = homeState(tester);
        items = byStem(state);
        final restoredA = items['a.heic']!;
        final restoredB = items['b.heic']!;
        final restoredC = items['c.heic']!;
        expect(restoredA.status, QueueItemStatus.pending);
        expect(restoredB.status, QueueItemStatus.pending);
        expect(restoredC.status, QueueItemStatus.converted);
        expect(restoredC.completedTarget, OutputTarget.hdrJpeg);
        expect(
          restoredC.completedAppleLivePhotoMode,
          AppleLivePhotoMode.googleJpeg,
        );
        expect(restoredB.photoOptions?.outputTarget, OutputTarget.appleHeic);
        expect(restoredB.photoOptions?.applePhotographicStyles3, isTrue);
        expect(restoredC.photoOptions?.jpegQuality, 90);

        unawaited(state.startBatchConversion());
        // Mutating the global default mid-round must not leak into the
        // confirmed round: A still executes its frozen OPPO-compatible HEIC
        // plan even though later rounds would now inherit HDR JPEG.
        for (var i = 0; i < 200 && restoredA.status != QueueItemStatus.running; i++) {
          await pumpReal(tester);
        }
        expect(restoredA.status, QueueItemStatus.running);
        state.conversionConfig.outputTarget = OutputTarget.hdrJpeg;
        await waitForTerminal(
          tester,
          () =>
              restoredA.status.isTerminal &&
              restoredB.status.isTerminal &&
              state.lastCompletedRound != null &&
              state.lastCompletedRound!.itemIds.length == 2,
          tenthsOfSecond: 1200,
        );

        expect(restoredA.status, QueueItemStatus.converted, reason: restoredA.errorMessage);
        expect(restoredB.status, QueueItemStatus.converted, reason: restoredB.errorMessage);
        expect(restoredC.status, QueueItemStatus.converted);
        final batchRound = state.lastCompletedRound!;
        expect(batchRound.itemIds, {restoredA.id, restoredB.id});
        expect(batchRound.stats.converted, 2);
        expect(
          batchRound.tasksById[restoredA.id]!.config.outputTarget,
          OutputTarget.oppoHeic,
        );
        expect(File('${temp.path}/out/a_iso.heic').existsSync(), isTrue);
        expect(File('${temp.path}/out/b_iso.heic').existsSync(), isTrue);
        final bTask = batchRound.tasksById[restoredB.id]!;
        expect(bTask.config.outputTarget, OutputTarget.appleHeic);
        expect(bTask.config.applePhotographicStyles, isTrue);
        expect(bTask.config.applePhotographicStyles3, isTrue);
        expect(
          await tester.runAsync(() => File(restoredC.outputPath).readAsBytes()),
          cOutputBytes,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip:
        !appleStill.existsSync() ||
        !appleMovie.existsSync() ||
        !oppoStill.existsSync(),
  );

  testWidgets(
    'reassessment after a default change keeps a completed Google export single-file',
    (tester) async {
      if (!appleStill.existsSync() || !appleMovie.existsSync()) return;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-phantom-pair-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'jpegQuality': 95,
        'skipExisting': false,
        'maxConcurrentJobs': 1,
        'appleLivePhotoDefaultPolicy': 'googleJpeg',
      });
      try {
        final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
        await tester.runAsync(() async {
          await appleStill.copy('${inputDir.path}/e.heic');
          await appleMovie.copy('${inputDir.path}/e.mov');
          await appleStill.copy('${inputDir.path}/f.heic');
        });
        await pumpApp(tester, temp);
        // The pair enters first so it can complete alone; f joins later as
        // the pending item that makes a second batch round selectable.
        await dropFiles(tester, [
          '${inputDir.path}/e.heic',
          '${inputDir.path}/e.mov',
        ], 1);

        var state = homeState(tester);
        final e = state.queueItems.single;
        expect(e.hasAppleLivePair, isTrue);
        expect(e.photoOptions, isNull, reason: 'e must inherit the default');
        unawaited(state.convertQueueItem(e.id));
        await waitForTerminal(
          tester,
          () => e.status.isTerminal && state.lastCompletedRound != null,
        );
        expect(e.status, QueueItemStatus.converted, reason: e.errorMessage);
        expect(e.appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
        expect(hasLivePhotoOutput(e), isFalse);

        // Inherit-then-change: the global default flips to Apple Live Photo,
        // which makes the completed item's probe fingerprint stale. A later
        // batch preflight re-probes it; the reassessment must not rewrite the
        // modes that produced its finished Google single-file export.
        await dropFiles(tester, ['${inputDir.path}/f.heic'], 2);
        state.conversionConfig.appleLivePhotoDefaultPolicy =
            AppleLivePhotoDefaultPolicy.appleLivePhoto;

        unawaited(state.startBatchConversion());
        for (var i = 0; i < 80 && !tester.any(find.byType(AlertDialog)); i++) {
          await pumpReal(tester);
        }
        if (tester.any(find.text('取消'))) {
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
        } else {
          // No confirmation needed: the round may already be running. Wait it
          // out so the reassessment has definitely finished either way.
          await waitForTerminal(
            tester,
            () => !state.isProcessing,
            tenthsOfSecond: 600,
          );
        }

        expect(
          e.appleLivePhotoMode,
          AppleLivePhotoMode.googleJpeg,
          reason: 'completed modes must survive reassessment',
        );
        expect(hasLivePhotoOutput(e), isFalse);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !appleStill.existsSync() || !appleMovie.existsSync(),
  );
}
