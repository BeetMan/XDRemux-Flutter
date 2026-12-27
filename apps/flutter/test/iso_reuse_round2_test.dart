import 'dart:async';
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

import 'native_library.dart';

void main() {
  setUp(CheckpointService.resetForTesting);

  final liveStill = Platform.environment['XDREMUX_ISO_LIVE_STILL'];
  final liveMovie = Platform.environment['XDREMUX_ISO_LIVE_MOVIE'];
  final liveSkip =
      liveStill == null ||
          liveMovie == null ||
          !File(liveStill).existsSync() ||
          !File(liveMovie).existsSync()
      ? 'needs XDREMUX_ISO_LIVE_STILL and XDREMUX_ISO_LIVE_MOVIE'
      : false;
  const colorOsPath = '../../../test-media/p0-2-verify/IMG20260807144352.heic';
  final colorOsStill = File(colorOsPath).absolute;
  final colorOsSkip = !colorOsStill.existsSync()
      ? 'needs ColorOS ProXDR sample'
      : false;

  setUpAll(() {
    final library = nativeCoreLibraryPath();
    expect(File(library).existsSync(), isTrue, reason: library);
  });

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 100),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  Future<void> pumpApp(WidgetTester tester, Directory temp) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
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
  }

  Future<bool> waitForDialog(WidgetTester tester) async {
    for (var i = 0; i < 200; i++) {
      await pumpReal(tester);
      if (tester.any(find.byKey(const Key('preflight-dialog')))) return true;
    }
    return tester.any(find.byKey(const Key('preflight-dialog')));
  }

  Future<void> cancelDialog(WidgetTester tester) async {
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  }

  Future<void> confirmDialog(WidgetTester tester) async {
    final confirm = find.descendant(
      of: find.byKey(const Key('preflight-dialog')),
      matching: find.byKey(const Key('preflight-confirm')),
    );
    await tester.tap(confirm);
    await tester.pump();
  }

  Future<void> waitRoundDone(
    WidgetTester tester,
    HomePageState state, {
    bool confirmDialogs = true,
  }) async {
    final previous = state.lastCompletedRound;
    for (var i = 0; i < 900; i++) {
      await pumpReal(tester);
      if (tester.any(find.byKey(const Key('preflight-dialog')))) {
        if (!confirmDialogs) {
          fail('unexpected overwrite confirmation during reuse');
        }
        await confirmDialog(tester);
      }
      if (!state.isProcessing &&
          state.lastCompletedRound != null &&
          state.lastCompletedRound != previous) {
        return;
      }
    }
    fail('timed out waiting for conversion');
  }

  Future<void> writeLegacyGoogleHeic({
    required String still,
    required String movie,
    required String output,
  }) async {
    final result = await Process.run(
      'cargo',
      [
        'test',
        '--locked',
        '-p',
        'xdremux-core',
        '--test',
        'motion_photo_export',
        'legacy_google_heic_fixture_writer',
        '--',
        '--exact',
        '--nocapture',
      ],
      workingDirectory: Directory('../..').absolute.path,
      environment: {
        ...Platform.environment,
        'XDREMUX_LEGACY_GOOGLE_STILL': still,
        'XDREMUX_LEGACY_GOOGLE_MOVIE': movie,
        'XDREMUX_LEGACY_GOOGLE_OUT': output,
      },
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(File(output).existsSync(), isTrue, reason: output);
  }

  test(
    'legacy Google HEIC is not the upgraded product; JPEG stays valid',
    () async {
      if (liveSkip != false) return;
      final tmp = Directory.systemTemp.createTempSync('xdremux-legacy-gheic-');
      try {
        final stillCopy = '${tmp.path}/IMG_3715.HEIC';
        final movieCopy = '${tmp.path}/IMG_3715.mov';
        File(liveStill!).copySync(stillCopy);
        File(liveMovie!).copySync(movieCopy);
        final legacy = '${tmp.path}/legacy_MP.heic';
        await writeLegacyGoogleHeic(
          still: stillCopy,
          movie: movieCopy,
          output: legacy,
        );
        expect(XdRemuxFFI.motionPhotoInspect(legacy)['isMotionPhoto'], isTrue);
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(legacy, 'google-heic'),
          isFalse,
        );

        final upgraded = '${tmp.path}/upgraded_MP.heic';
        final upgradedReport = XdRemuxFFI.exportGoogleMotionPhoto(
          stillCopy,
          movieCopy,
          upgraded,
          'google-heic',
        );
        expect(upgradedReport['success'], isTrue, reason: '$upgradedReport');
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(upgraded, 'google-heic'),
          isTrue,
        );

        final jpeg = '${tmp.path}/pair_MP.jpg';
        final jpegReport = XdRemuxFFI.exportGoogleMotionPhoto(
          stillCopy,
          movieCopy,
          jpeg,
          'google-jpeg',
        );
        expect(jpegReport['success'], isTrue, reason: '$jpegReport');
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(jpeg, 'google-jpeg'),
          isTrue,
        );
      } finally {
        tmp.deleteSync(recursive: true);
      }
    },
    skip: liveSkip,
    // A fresh checkout also compiles the Rust fixture writer in debug mode.
    timeout: const Timeout(Duration(minutes: 3)),
  );

  testWidgets(
    'restored Google HEIC skips only the upgraded product and keeps provenance',
    (tester) async {
      if (liveSkip != false) return;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-google-heic-reuse-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'skipExisting': true,
        'maxConcurrentJobs': 1,
        'appleLivePhotoDefaultPolicy': 'googleHeic',
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await File(liveStill!).copy('${inputDir.path}/e.heic');
          await File(liveMovie!).copy('${inputDir.path}/e.mov');
        });
        await pumpApp(tester, temp);
        await dropFiles(tester, [
          '${inputDir.path}/e.heic',
          '${inputDir.path}/e.mov',
        ], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.hasAppleLivePair, isTrue);
        final output = File(item.outputPath);
        output.parent.createSync(recursive: true);
        await tester.runAsync(
          () => writeLegacyGoogleHeic(
            still: '${inputDir.path}/e.heic',
            movie: '${inputDir.path}/e.mov',
            output: output.path,
          ),
        );
        final legacyBytes = output.readAsBytesSync();
        item.publishedOutputPaths
          ..clear()
          ..add(output.path);
        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;

        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.pending);
        expect(output.readAsBytesSync(), legacyBytes);

        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(output.path, 'google-heic'),
          isTrue,
        );
        final upgradedBytes = output.readAsBytesSync();
        expect(upgradedBytes, isNot(legacyBytes));

        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, confirmDialogs: false);
        expect(item.status, QueueItemStatus.skippedExisting);
        expect(output.readAsBytesSync(), upgradedBytes);

        item.publishedOutputPaths.clear();
        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;
        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(output.readAsBytesSync(), upgradedBytes);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
    skip: liveSkip != false,
  );

  testWidgets('restored Google JPEG still reuses a verified own product', (
    tester,
  ) async {
    if (liveSkip != false) return;
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-google-jpeg-reuse-'),
    ))!;
    SharedPreferences.setMockInitialValues({
      'outputDirectory': '${temp.path}/out',
      'outputMode': 'oppo',
      'outputContainer': 'heic',
      'skipExisting': true,
      'maxConcurrentJobs': 1,
      'appleLivePhotoDefaultPolicy': 'googleJpeg',
    });
    try {
      final inputDir = Directory('${temp.path}/in')
        ..createSync(recursive: true);
      await tester.runAsync(() async {
        await File(liveStill!).copy('${inputDir.path}/j.heic');
        await File(liveMovie!).copy('${inputDir.path}/j.mov');
      });
      await pumpApp(tester, temp);
      await dropFiles(tester, [
        '${inputDir.path}/j.heic',
        '${inputDir.path}/j.mov',
      ], 1);

      final state = homeState(tester);
      final item = state.queueItems.single;
      unawaited(state.startBatchConversion());
      await waitRoundDone(tester, state);
      expect(item.status, QueueItemStatus.converted, reason: item.errorMessage);
      expect(item.appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
      final output = File(item.outputPath);
      final bytes = output.readAsBytesSync();
      expect(
        XdRemuxFFI.verifyGoogleMotionPhotoOutput(output.path, 'google-jpeg'),
        isTrue,
      );

      item.status = QueueItemStatus.pending;
      item.redoPending = false;
      item.finishedAt = null;
      unawaited(state.startBatchConversion());
      await waitRoundDone(tester, state, confirmDialogs: false);
      expect(item.status, QueueItemStatus.skippedExisting);
      expect(output.readAsBytesSync(), bytes);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => temp.delete(recursive: true));
    }
  }, skip: liveSkip != false);

  testWidgets(
    'qualified Styles 3 output skips after restore; redo and provenance stay intact',
    (tester) async {
      if (colorOsSkip != false) return;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-styles3-reuse-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': true,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final input = File('${inputDir.path}/styles.heic');
        await tester.runAsync(() => colorOsStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(
          state.updatePhotoOptionsForItem(
            item.id,
            (options) => options.copyWith(
              outputTarget: OutputTarget.appleHeic,
              applePhotographicStyles: true,
              applePhotographicStyles3: true,
            ),
          ),
          isTrue,
        );

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final output = File(item.outputPath);
        expect(XdRemuxFFI.verifyStyles3Output(output.path), isTrue);
        final plan = XdRemuxFFI.planOutput(
          output.path,
          outputMode: 'apple',
          oppoCompatibility: 'off',
          oppoCameraTail: 'off',
          applePhotographicStyles: true,
          applePhotographicStyles3: true,
        );
        expect(plan['convertible'], isFalse, reason: '$plan');
        expect(plan['requestSatisfied'], isTrue, reason: '$plan');
        expect(
          ImportProbe.probeSync(
            output.path,
            layers: RequestedLayers(
              styles: true,
              styles3: true,
              outputMode: 'apple',
            ),
          ).isRequestedOutput,
          isTrue,
        );
        final convertedBytes = output.readAsBytesSync();
        expect(item.publishedOutputPaths, contains(output.path));

        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, confirmDialogs: false);
        expect(item.status, QueueItemStatus.skippedExisting);
        expect(output.readAsBytesSync(), convertedBytes);

        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.skippedExisting);
        expect(item.redoPending, isFalse);

        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(XdRemuxFFI.verifyStyles3Output(output.path), isTrue);

        item.publishedOutputPaths.clear();
        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;
        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.publishedOutputPaths, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
    skip: colorOsSkip != false,
  );
}
