import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/file_action_service.dart';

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

  Future<void> confirmPreflightIfShown(WidgetTester tester) async {
    final dialog = find.byKey(const Key('preflight-dialog'));
    if (!tester.any(dialog)) return;
    final confirm = find.descendant(
      of: dialog,
      matching: find.byKey(const Key('preflight-confirm')),
    );
    if (tester.any(confirm)) {
      await tester.tap(confirm);
      await tester.pump();
    }
  }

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

  Map<String, QueueItem> byStem(HomePageState state) => {
    for (final item in state.queueItems) item.fileName: item,
  };

  Future<void> openDetails(
    WidgetTester tester,
    String fileName, {
    bool settle = true,
  }) async {
    // During conversion the progress strip repeats the current file name;
    // the queue-card copy is the later exact text in traversal order.
    final cardName = find.text(fileName).last;
    await tester.ensureVisible(cardName);
    await tester.tap(cardName);
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
    }
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
  }

  Future<void> closeDetails(WidgetTester tester, {bool settle = true}) async {
    final session = find.byType(PhotoDetailsSession);
    expect(session, findsOneWidget);
    await tester.tap(
      find.descendant(of: session, matching: find.byIcon(Icons.close)).first,
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
    }
    expect(find.byType(PhotoDetailsSession), findsNothing);
  }

  Future<void> chooseDropdownItem(
    WidgetTester tester,
    Finder dropdown,
    String label,
  ) async {
    await tester.ensureVisible(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<void> tapOutputTarget(WidgetTester tester, OutputTarget target) async {
    final choices = find.byKey(const Key('photo-output-targets'));
    if (!tester.any(choices)) {
      final dropdown = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(ColorOsDropdown<OutputTarget>),
      );
      expect(dropdown, findsOneWidget);
      expect(
        tester.widget<ColorOsDropdown<OutputTarget>>(dropdown).onChanged,
        isNotNull,
      );
      await chooseDropdownItem(tester, dropdown, target.appTitle);
      return;
    }
    expect(choices, findsOneWidget);
    await tester.ensureVisible(choices);
    await tester.pumpAndSettle();
    final choice = find.byKey(ValueKey(target));
    expect(tester.widget<ColorOsChip>(choice).onPressed, isNotNull);
    await tester.tap(choice);
    await tester.pumpAndSettle();
  }

  Future<void> setQuality(
    WidgetTester tester,
    QueueItem item,
    int target,
  ) async {
    final slider = find.byType(Slider);
    expect(slider, findsOneWidget);
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    final topLeft = tester.getTopLeft(slider);
    final size = tester.getSize(slider);
    final fraction = (target - 50) / 50;
    const horizontalInset = 24.0;
    final trackWidth = (size.width - horizontalInset * 2).clamp(
      1.0,
      double.infinity,
    );
    await tester.tapAt(
      topLeft +
          Offset(horizontalInset + trackWidth * fraction, size.height / 2),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 12 && item.photoOptions?.jpegQuality != target; i++) {
      final current = item.photoOptions?.jpegQuality;
      if (current == null) break;
      await tester.sendKeyEvent(
        current < target
            ? LogicalKeyboardKey.arrowRight
            : LogicalKeyboardKey.arrowLeft,
      );
      await tester.pumpAndSettle();
    }
    expect(item.photoOptions?.jpegQuality, target);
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

  testWidgets(
    'photo details edit, independent conversion, restart, and batch regression',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-details-e2e-'),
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
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1200, 900);
        addTearDown(tester.view.reset);
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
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

        // Browse A and close without editing: it must remain purely inherited.
        await openDetails(tester, 'a.heic');
        await closeDetails(tester);
        expect(a.hasCustomPhotoSettings, isFalse);

        // B receives a persistent per-photo conversion-options snapshot.
        await openDetails(tester, 'b.heic');
        await tapOutputTarget(tester, OutputTarget.appleHeic);
        final styles3 = find.widgetWithText(ColorOsSwitchRow, '摄影风格 3');
        await tester.ensureVisible(styles3);
        await tester.tap(styles3);
        await tester.pumpAndSettle();
        expect(b.photoOptions?.outputTarget, OutputTarget.appleHeic);
        expect(b.photoOptions?.applePhotographicStyles3, isTrue);
        expect(find.text('自定义'), findsWidgets);
        await closeDetails(tester);

        // C chooses a Google JPEG container and a per-photo quality.
        await openDetails(tester, 'c.heic');
        final modeDropdown = find.descendant(
          of: find.byType(PhotoDetailsSession),
          matching: find.byType(ColorOsDropdown<String>),
        );
        expect(modeDropdown, findsOneWidget);
        await chooseDropdownItem(tester, modeDropdown, 'Google 动态照片 JPEG');
        expect(
          c.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.googleJpeg,
        );
        expect(find.byKey(const Key('photo-output-targets')), findsNothing);
        expect(find.textContaining('Google 动态照片 JPEG'), findsWidgets);
        await setQuality(tester, c, 90);
        expect(c.photoOptions?.jpegQuality, 90);

        // The details footer starts exactly this photo. Admission reassessment
        // is asynchronous after the mode edit, so a real user cannot start it
        // until the primary action becomes enabled.
        for (
          var i = 0;
          i < 100 && (c.admissionCheckInProgress || !state.canEditQueue);
          i++
        ) {
          await pumpReal(tester);
        }
        // The final asynchronous probe mutation can be observed in the same
        // frame that only marks details dirty; flush that frame before
        // inspecting the footer action.
        await tester.pump();
        expect(state.canEditQueue, isTrue);
        final convertButton = tester.widget<ColorOsButton>(
          find.widgetWithText(ColorOsButton, '转换这张'),
        );
        expect(convertButton.onPressed, isNotNull);
        // Close and reopen while the round is running; the same item keeps
        // its live progress.
        await tester.tap(find.text('转换这张'));
        await tester.pump();
        await pumpReal(tester, const Duration(milliseconds: 80));
        if (c.status == QueueItemStatus.running) {
          expect(find.text('正在转换'), findsOneWidget);
          await closeDetails(tester, settle: false);
          await openDetails(tester, 'c.heic', settle: false);
          expect(find.text('正在转换'), findsOneWidget);
        }
        await waitForTerminal(
          tester,
          () => c.status.isTerminal && state.lastCompletedRound != null,
        );
        expect(c.status, QueueItemStatus.converted, reason: c.errorMessage);
        expect(a.status, QueueItemStatus.pending);
        expect(b.status, QueueItemStatus.pending);
        expect(state.lastCompletedRound!.itemIds, {c.id});
        expect(c.outputPath, endsWith('_MP.jpg'));
        expect(c.completedTarget, OutputTarget.hdrJpeg);
        expect(c.completedAppleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
        expect(c.publishedOutputPaths, [c.outputPath]);
        expect(File(c.outputPath).existsSync(), isTrue);
        expect(
          File(c.outputPath.replaceFirst('.jpg', '.mov')).existsSync(),
          isFalse,
        );
        final cBytes = await tester.runAsync(
          () => File(c.outputPath).readAsBytes(),
        );
        await tester.pumpAndSettle();
        expect(find.text('实际结果'), findsOneWidget);
        expect(find.textContaining('单文件'), findsWidgets);
        expect(find.text('重新转换'), findsWidgets);
        expect(
          find.text('分享'),
          FileActionService.canShareFiles ? findsOneWidget : findsNothing,
        );
        await closeDetails(tester);

        // Restart the app in place only after the serialized checkpoint write
        // has landed; under a fully parallel test run the write can lag the
        // conversion callback by more than one frame. Poll the durable file
        // rather than the in-memory write queue because checkpoint saves are
        // deliberately fire-and-forget in production.
        final checkpointFile = File('${temp.path}/xdremux_checkpoint.jsonl');
        var persistedConvertedC = false;
        for (var i = 0; i < 300 && !persistedConvertedC; i++) {
          if (checkpointFile.existsSync()) {
            // Synchronous reads are intentional here: one long runAsync would
            // starve the fake-async zone continuations used by the checkpoint
            // write chain, while these short real-async pumps let it finish.
            persistedConvertedC = checkpointFile.readAsLinesSync().any(
              (line) =>
                  line.contains('/c.heic","outputPath"') &&
                  line.contains('"status":"converted"'),
            );
          }
          if (!persistedConvertedC) {
            await pumpReal(tester, const Duration(milliseconds: 50));
          }
        }
        if (!persistedConvertedC) {
          throw StateError('checkpoint did not persist the converted C item');
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpReal(tester, const Duration(milliseconds: 200));
        await tester.pumpWidget(const XdRemuxApp());
        for (var i = 0; i < 240 && !tester.any(find.text('恢复')); i++) {
          await pumpReal(tester);
        }
        expect(find.text('恢复'), findsOneWidget);
        await tester.tap(find.text('恢复'));
        await tester.pump();
        for (var i = 0; i < 240; i++) {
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
        expect(restoredA.hasCustomPhotoSettings, isFalse);
        expect(restoredB.photoOptions?.outputTarget, OutputTarget.appleHeic);
        expect(restoredB.photoOptions?.applePhotographicStyles3, isTrue);
        expect(restoredC.photoOptions?.jpegQuality, 90);
        expect(restoredC.completedPhotoOptions?.jpegQuality, 90);
        expect(
          restoredC.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.googleJpeg,
        );
        expect(restoredC.status, QueueItemStatus.converted);
        expect(restoredC.publishedOutputPaths, [restoredC.outputPath]);

        // The normal batch action selects only pending A/B. C's published
        // Google single file is neither re-converted nor overwritten.
        final convert = find.byKey(const Key('batch-primary'));
        expect(convert.hitTestable(), findsOneWidget);
        await tester.tap(convert);
        await tester.pump();
        await waitForTerminal(
          tester,
          () =>
              restoredA.status.isTerminal &&
              restoredB.status.isTerminal &&
              state.lastCompletedRound != null &&
              state.lastCompletedRound!.itemIds.length == 2,
          tenthsOfSecond: 1400,
        );
        expect(
          restoredA.status,
          QueueItemStatus.converted,
          reason: restoredA.errorMessage,
        );
        expect(
          restoredB.status,
          QueueItemStatus.converted,
          reason: restoredB.errorMessage,
        );
        expect(restoredC.status, QueueItemStatus.converted);
        expect(state.lastCompletedRound!.itemIds, {restoredA.id, restoredB.id});
        expect(
          state
              .lastCompletedRound!
              .tasksById[restoredA.id]!
              .config
              .outputTarget,
          OutputTarget.oppoHeic,
        );
        final bTask = state.lastCompletedRound!.tasksById[restoredB.id]!;
        expect(bTask.config.outputTarget, OutputTarget.appleHeic);
        expect(bTask.config.applePhotographicStyles3, isTrue);
        expect(bTask.config.applePhotographicStyles, isTrue);
        expect(
          await tester.runAsync(() => File(restoredC.outputPath).readAsBytes()),
          cBytes,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip:
        !appleStill.existsSync() ||
        !appleMovie.existsSync() ||
        !oppoStill.existsSync(),
  );

  testWidgets('details reopen re-reads a repaired output directory', (
    tester,
  ) async {
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-details-repair-'),
    ))!;
    final target = File('${temp.path}/out')..writeAsStringSync('obstacle');
    SharedPreferences.setMockInitialValues({
      'outputDirectory': target.path,
      'outputMode': 'apple',
      'outputContainer': 'heic',
      'skipExisting': false,
    });
    try {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.reset);
      final input = await tester.runAsync(
        () => oppoStill.copy('${temp.path}/photo.heic'),
      );
      await pumpApp(tester, temp);
      await dropFiles(tester, [input!.path], 1);
      final state = homeState(tester);
      final id = state.queueItems.single.id;

      await openDetails(tester, 'photo.heic');
      expect(
        state.photoExecutionPlanForItem(id)!.blockers.map((b) => b.kind.name),
        contains('outputParentIsFile'),
      );
      await closeDetails(tester);
      expect(find.byType(PhotoDetailsSession), findsNothing);

      await tester.runAsync(() async {
        await target.delete();
        await Directory(target.path).create();
      });
      await openDetails(tester, 'photo.heic');
      expect(
        state.photoExecutionPlanForItem(id)!.blockers.map((b) => b.kind.name),
        isNot(contains('outputParentIsFile')),
      );
      await closeDetails(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
      );
    }
  }, skip: !oppoStill.existsSync());
}
