import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/xdremux_service.dart';

/// Desktop mixed-queue acceptance for B4 section 3.
///
/// Runs inside the real macOS Flutter app: native drop channel, details
/// sheet, confirmations, and queue buttons. Samples stay outside the
/// worktree. Skip when the private HEIC/MOV fixtures are absent.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final playground =
      Platform.environment['XDREMUX_PLAYGROUND'] ?? '/Volumes/MacData/XDRemux';
  final sampleDir = '$playground/test-media/p0-2-verify';
  final workRoot =
      Platform.environment['XDREMUX_B4_WORKDIR'] ??
      '$playground/b4-cross-platform-run/desktop-mixed-queue';

  final oppoStill = File('$sampleDir/IMG20260807144352.heic');
  final appleStill = File('$sampleDir/IMG_3715.HEIC');
  final appleMovie = File('$sampleDir/IMG_3715.mov');
  final samplesReady =
      oppoStill.existsSync() &&
      appleStill.existsSync() &&
      appleMovie.existsSync();

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 100),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  HomePageState homeState(WidgetTester tester) =>
      tester.state<HomePageState>(find.byType(HomePage));

  Future<void> dropFiles(
    WidgetTester tester,
    List<String> paths,
    int expectedCount,
  ) async {
    final dropCall = const StandardMethodCodec().encodeMethodCall(
      MethodCall('onFilesDropped', paths),
    );
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'xdremux/drop',
      dropCall,
      (_) {},
    );
    final state = homeState(tester);
    for (var i = 0; i < 180; i++) {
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
    final segmented = find.byType(SegmentedButton<OutputTarget>);
    if (tester.any(segmented)) {
      await tester.ensureVisible(segmented);
      await tester.pumpAndSettle();
      final widget = tester.widget<SegmentedButton<OutputTarget>>(segmented);
      expect(widget.onSelectionChanged, isNotNull);
      final index = widget.segments.indexWhere(
        (segment) => segment.value == target,
      );
      expect(index, isNonNegative);
      final topLeft = tester.getTopLeft(segmented);
      final size = tester.getSize(segmented);
      await tester.tapAt(
        topLeft +
            Offset(
              size.width * (index + 0.5) / widget.segments.length,
              size.height / 2,
            ),
      );
      await tester.pumpAndSettle();
      return;
    }
    final dropdown = find.byType(DropdownButtonFormField<OutputTarget>);
    expect(dropdown, findsOneWidget);
    await chooseDropdownItem(tester, dropdown, target.appTitle);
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
    int tenthsOfSecond = 1800,
  }) async {
    for (var i = 0; i < tenthsOfSecond; i++) {
      await pumpReal(tester);
      final confirm = find.text('继续转换');
      if (tester.any(confirm)) {
        await tester.tap(confirm);
        await tester.pump();
      }
      if (done()) return;
    }
    fail('timed out waiting for conversion');
  }

  Future<void> waitUntilEditable(WidgetTester tester) async {
    final state = homeState(tester);
    for (var i = 0; i < 100 && !state.canEditQueue; i++) {
      await pumpReal(tester);
    }
    expect(state.canEditQueue, isTrue);
  }

  Future<void> dismissResumeIfPresent(WidgetTester tester) async {
    for (var i = 0; i < 40; i++) {
      await pumpReal(tester);
      if (tester.any(find.text('放弃'))) {
        await tester.tap(find.text('放弃'));
        await tester.pumpAndSettle();
        return;
      }
      if (tester.any(find.byType(HomePage))) return;
    }
  }

  testWidgets(
    'desktop mixed queue converts C alone, restores B, then batch finishes A/B',
    (tester) async {
      if (!samplesReady) {
        return;
      }

      final root = Directory(workRoot);
      if (root.existsSync()) {
        root.deleteSync(recursive: true);
      }
      root.createSync(recursive: true);
      final inputDir = Directory('${root.path}/in')..createSync();
      final outputDir = Directory('${root.path}/out')..createSync();
      final compareDir = Directory('${root.path}/compare')..createSync();
      await oppoStill.copy('${inputDir.path}/A.heic');
      await oppoStill.copy('${inputDir.path}/B.heic');
      await appleStill.copy('${inputDir.path}/IMG_3715.HEIC');
      await appleMovie.copy('${inputDir.path}/IMG_3715.mov');

      await XdRemuxService.saveConfig(
        ConversionConfig(
          language: AppLanguage.chinese,
          outputMode: OutputMode.oppo,
          outputContainer: OutputContainer.heic,
          jpegQuality: 95,
          outputDirectory: outputDir.path,
          skipExisting: false,
          maxConcurrentJobs: 1,
          livePhotoBundle: true,
          applePhotographicStyles: false,
          applePhotographicStyles3: false,
        ),
      );
      CheckpointService.resetForTesting();
      final supportDir = await getApplicationSupportDirectory();
      final support = File('${supportDir.path}/xdremux_checkpoint.jsonl');
      if (support.existsSync()) {
        support.deleteSync();
      }

      await tester.pumpWidget(const XdRemuxApp());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 3)),
      );
      await tester.pump();
      await dismissResumeIfPresent(tester);
      expect(find.textContaining('XDRemux'), findsWidgets);

      await dropFiles(tester, [
        '${inputDir.path}/A.heic',
        '${inputDir.path}/B.heic',
        '${inputDir.path}/IMG_3715.HEIC',
        '${inputDir.path}/IMG_3715.mov',
      ], 3);

      var state = homeState(tester);
      var items = byStem(state);
      final a = items['A.heic']!;
      final b = items['B.heic']!;
      final c = items['IMG_3715.HEIC']!;
      expect(c.hasAppleLivePair, isTrue);
      expect(state.queueItems, hasLength(3));

      await openDetails(tester, 'A.heic');
      await closeDetails(tester);
      expect(a.hasCustomPhotoSettings, isFalse);

      await openDetails(tester, 'B.heic');
      await tapOutputTarget(tester, OutputTarget.appleHeic);
      final styles3 = find.widgetWithText(SwitchListTile, '摄影风格 3');
      await tester.ensureVisible(styles3);
      await tester.tap(styles3);
      await tester.pumpAndSettle();
      expect(b.photoOptions?.outputTarget, OutputTarget.appleHeic);
      expect(b.photoOptions?.applePhotographicStyles3, isTrue);
      expect(find.text('自定义'), findsWidgets);
      await closeDetails(tester);

      await openDetails(tester, 'IMG_3715.HEIC');
      final modeDropdown = find.descendant(
        of: find.byType(PhotoDetailsSession),
        matching: find.byType(DropdownButtonFormField<String>),
      );
      expect(modeDropdown, findsOneWidget);
      await chooseDropdownItem(tester, modeDropdown, 'Google 动态照片 JPEG');
      expect(
        c.appleLivePhotoModeOverride,
        AppleLivePhotoModeSelection.googleJpeg,
      );
      await setQuality(tester, c, 90);
      await waitUntilEditable(tester);
      await tester.tap(find.text('转换这张'));
      await tester.pump();
      await pumpReal(tester, const Duration(milliseconds: 80));
      if (c.status == QueueItemStatus.running) {
        // Real conversion can finish before the details progress strip paints.
        // Re-open details and keep waiting on the same task.
        await closeDetails(tester, settle: false);
        await openDetails(tester, 'IMG_3715.HEIC', settle: false);
        expect(find.byType(PhotoDetailsSession), findsOneWidget);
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
      expect(c.completedAppleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
      expect(c.publishedOutputPaths, [c.outputPath]);
      expect(
        c.completedPhotoOptions?.jpegQuality ?? c.photoOptions?.jpegQuality,
        90,
      );
      expect(File(c.outputPath).existsSync(), isTrue);
      expect(
        XdRemuxFFI.verifyGoogleMotionPhotoOutput(c.outputPath, 'google-jpeg'),
        isTrue,
      );
      final shareFiles = await OutputExportService().filesFor(c);
      expect(shareFiles, [c.outputPath]);
      await closeDetails(tester);

      final cCopy = File('${compareDir.path}/C_MP.jpg');
      await File(c.outputPath).copy(cCopy.path);
      final cBytes = await File(c.outputPath).readAsBytes();

      final checkpointFile = File(
        '${(await getApplicationSupportDirectory()).path}/xdremux_checkpoint.jsonl',
      );
      var persistedConvertedC = false;
      for (var i = 0; i < 300 && !persistedConvertedC; i++) {
        if (checkpointFile.existsSync()) {
          persistedConvertedC = checkpointFile.readAsLinesSync().any(
            (line) =>
                line.contains('IMG_3715.HEIC') &&
                line.contains('"status":"converted"'),
          );
        }
        if (!persistedConvertedC) {
          await pumpReal(tester, const Duration(milliseconds: 50));
        }
      }
      expect(persistedConvertedC, isTrue);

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
      final restoredA = items['A.heic']!;
      final restoredB = items['B.heic']!;
      final restoredC = items['IMG_3715.HEIC']!;
      expect(restoredA.hasCustomPhotoSettings, isFalse);
      expect(restoredB.photoOptions?.outputTarget, OutputTarget.appleHeic);
      expect(restoredB.photoOptions?.applePhotographicStyles3, isTrue);
      expect(find.text('自定义'), findsWidgets);
      expect(restoredC.status, QueueItemStatus.converted);
      expect(await File(restoredC.outputPath).readAsBytes(), cBytes);

      await waitUntilEditable(tester);
      final fab = tester
          .widgetList<FloatingActionButton>(find.byType(FloatingActionButton))
          .singleWhere((button) => button.heroTag == 'duo-primary-action');
      expect(fab.onPressed, isNotNull);
      await tester.tap(find.byWidget(fab));
      await tester.pump();
      await waitForTerminal(
        tester,
        () =>
            restoredA.status.isTerminal &&
            restoredB.status.isTerminal &&
            state.lastCompletedRound != null &&
            state.lastCompletedRound!.itemIds.length == 2,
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
      expect(state.lastCompletedRound!.stats.converted, 2);
      expect(
        state.lastCompletedRound!.tasksById[restoredA.id]!.config.outputTarget,
        OutputTarget.oppoHeic,
      );
      expect(
        state.lastCompletedRound!.tasksById[restoredB.id]!.config.outputTarget,
        OutputTarget.appleHeic,
      );
      expect(
        state
            .lastCompletedRound!
            .tasksById[restoredB.id]!
            .config
            .applePhotographicStyles3,
        isTrue,
      );
      expect(File(restoredA.outputPath).existsSync(), isTrue);
      expect(XdRemuxFFI.verifyStylesOutput(restoredB.outputPath), isTrue);
      expect(await File(restoredC.outputPath).readAsBytes(), cBytes);
      expect(await cCopy.readAsBytes(), cBytes);

      File('${root.path}/result.txt').writeAsStringSync(
        [
          'A=${restoredA.outputPath}',
          'B=${restoredB.outputPath}',
          'C=${restoredC.outputPath}',
          'C_quality=${restoredC.completedPhotoOptions?.jpegQuality}',
          'batch=${state.lastCompletedRound!.stats.converted}',
        ].join('\n'),
      );
    },
    skip: !samplesReady,
    timeout: const Timeout(Duration(minutes: 8)),
  );
}
