import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_preview.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/widgets/photo_preview.dart';
import 'package:xdremux/widgets/photo_viewer.dart';

import 'support/isolated_path_provider.dart';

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
  final workParent =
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
    await tester.pump();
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

  Future<PhotoPreviewController> waitForPhoto(
    WidgetTester tester,
    QueueItem item,
  ) async {
    final card = tester.widget<PhotoPreviewCard>(find.byType(PhotoPreviewCard));
    expect(card.item.id, item.id);
    final preview = card.controller;
    for (var i = 0; i < 150 && (preview.loading || preview.rendering); i++) {
      await pumpReal(tester);
    }
    await tester.pumpAndSettle();
    expect(preview.itemId, item.id);
    expect(preview.rendering, isFalse);
    expect(preview.frame?.nativeId, isNotNull);
    expect(find.byType(AppKitView), findsOneWidget);
    return preview;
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
    if (tester.any(choices)) {
      await tester.ensureVisible(choices);
      await tester.pumpAndSettle();
      final choice = find.byKey(ValueKey(target));
      expect(tester.widget<ColorOsChip>(choice).onPressed, isNotNull);
      await tester.tap(choice);
      await tester.pumpAndSettle();
      return;
    }
    final dropdown = find.byType(ColorOsDropdown<OutputTarget>);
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

  Future<List<int>?> readIfPresent(File file) async {
    if (!file.existsSync()) return null;
    return file.readAsBytes();
  }

  void installPathIsolation({
    required String supportPath,
    required String temporaryPath,
  }) {
    PathProviderPlatform.instance = IsolatedPathProvider(
      supportPath: supportPath,
      temporaryPath: temporaryPath,
    );
    CheckpointService.resetForTesting();
  }

  testWidgets(
    'desktop mixed queue converts C alone, restores B, then batch finishes A/B',
    (tester) async {
      final parent = Directory(workParent)..createSync(recursive: true);
      final keepFile = File('${parent.path}/KEEP.txt');
      if (!keepFile.existsSync()) {
        keepFile.writeAsStringSync('b4-keep\n');
      }
      final keepBefore = keepFile.readAsBytesSync();

      final mockUser = Directory('${parent.path}/mock-user')
        ..createSync(recursive: true);
      final mockCheckpoint = File('${mockUser.path}/xdremux_checkpoint.jsonl');
      final mockPrefs = File('${mockUser.path}/prefs.json');
      if (!mockCheckpoint.existsSync()) {
        mockCheckpoint.writeAsStringSync(
          '{"type":"header","configHash":"mock-user","totalJobs":1,'
          '"startedAt":"2026-12-20T00:00:00.000","appVersion":"0.4.8"}\n'
          '{"type":"item","inputPath":"/mock/user.heic","outputPath":"/mock/user_iso.heic",'
          '"status":"pending"}\n',
        );
      }
      if (!mockPrefs.existsSync()) {
        mockPrefs.writeAsStringSync(
          '{"outputMode":"apple","jpegQuality":70,"skipExisting":true}\n',
        );
      }
      final mockCheckpointBefore = mockCheckpoint.readAsBytesSync();
      final mockPrefsBefore = mockPrefs.readAsBytesSync();

      final home = Platform.environment['HOME'] ?? '';
      final realCheckpoint = File(
        '$home/Library/Application Support/com.example.xdremux/xdremux_checkpoint.jsonl',
      );
      final realPrefs = File(
        '$home/Library/Preferences/com.example.xdremux.plist',
      );
      final realCheckpointBefore = await readIfPresent(realCheckpoint);
      final realPrefsBefore = await readIfPresent(realPrefs);

      final root = parent.createTempSync('run-');
      final inputDir = Directory('${root.path}/in')..createSync();
      final outputDir = Directory('${root.path}/out')..createSync();
      final compareDir = Directory('${root.path}/compare')..createSync();
      final supportDir = Directory('${root.path}/support')..createSync();
      final tempDir = Directory('${root.path}/tmp')..createSync();
      await oppoStill.copy('${inputDir.path}/A.heic');
      await oppoStill.copy('${inputDir.path}/B.heic');
      await appleStill.copy('${inputDir.path}/IMG_3715.HEIC');
      await appleMovie.copy('${inputDir.path}/IMG_3715.mov');

      installPathIsolation(
        supportPath: supportDir.path,
        temporaryPath: tempDir.path,
      );
      SharedPreferences.setMockInitialValues({
        'language': 'chinese',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'jpegQuality': 95,
        'outputDirectory': outputDir.path,
        'skipExisting': false,
        'maxConcurrentJobs': 1,
        'livePhotoBundle': true,
        'applePhotographicStyles': false,
        'applePhotographicStyles3': false,
      });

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

      await tester.pumpWidget(const XdRemuxApp());
      installPathIsolation(
        supportPath: supportDir.path,
        temporaryPath: tempDir.path,
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 3)),
      );
      await tester.pump();
      expect((await getApplicationSupportDirectory()).path, supportDir.path);
      expect(find.text('放弃'), findsNothing);
      expect(find.text('恢复'), findsNothing);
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
      final preview = await waitForPhoto(tester, a);
      final opening = preview.frame;
      debugPrint('A: ${preview.role.name}, HDR=${opening?.isHdr}');
      await tester.tap(find.byKey(const Key('photo-preview-open')));
      await tester.pumpAndSettle();
      final viewer = tester.widget<PhotoViewer>(find.byType(PhotoViewer));
      expect(viewer.preview.frame, same(opening));
      expect(find.byType(AppKitView), findsOneWidget);
      if (opening!.displayHdr) {
        expect(opening.isHdr, isTrue);
        final canvas = find.byKey(const Key('photo-viewer'));
        final press = await tester.startGesture(tester.getCenter(canvas));
        await pumpReal(tester, const Duration(milliseconds: 320));
        expect(find.text('SDR'), findsOneWidget);
        await press.up();
        await tester.pumpAndSettle();
        expect(find.text('HDR'), findsOneWidget);
        expect(viewer.preview.frame, same(opening));
      }
      await tester.tap(find.byTooltip('下一张'));
      await tester.pumpAndSettle();
      expect(viewer.preview.itemId, b.id);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      await waitForPhoto(tester, b);
      expect(a.hasCustomPhotoSettings, isFalse);

      await tapOutputTarget(tester, OutputTarget.appleHeic);
      final styles3 = find.widgetWithText(ColorOsSwitchRow, '摄影风格 3');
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
        matching: find.byType(ColorOsDropdown<String>),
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
      var detailsReentry = 'not_observed';
      if (c.status == QueueItemStatus.running) {
        final runningId = c.id;
        await closeDetails(tester, settle: false);
        await openDetails(tester, 'IMG_3715.HEIC', settle: false);
        final reopened = byStem(homeState(tester))['IMG_3715.HEIC']!;
        expect(reopened.id, runningId);
        if (reopened.status == QueueItemStatus.running) {
          detailsReentry = 'observed';
        }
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
      final product = await waitForPhoto(tester, c);
      expect(product.role, PreviewRole.output);
      expect(product.frame?.hasGainMap, isTrue);
      debugPrint('C: ${product.role.name}, HDR=${product.frame?.isHdr}');
      await closeDetails(tester);

      final cCopy = File('${compareDir.path}/C_MP.jpg');
      await File(c.outputPath).copy(cCopy.path);
      final cBytes = await File(c.outputPath).readAsBytes();

      final checkpointFile = File(
        '${supportDir.path}/xdremux_checkpoint.jsonl',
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
      installPathIsolation(
        supportPath: supportDir.path,
        temporaryPath: tempDir.path,
      );
      await tester.pumpWidget(const XdRemuxApp());
      installPathIsolation(
        supportPath: supportDir.path,
        temporaryPath: tempDir.path,
      );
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
      final start = find.byKey(const Key('batch-primary'));
      expect(tester.widget<ColorOsButton>(start).onPressed, isNotNull);
      await tester.tap(start);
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

      expect(keepFile.readAsBytesSync(), keepBefore);
      expect(mockCheckpoint.readAsBytesSync(), mockCheckpointBefore);
      expect(mockPrefs.readAsBytesSync(), mockPrefsBefore);
      expect(await readIfPresent(realCheckpoint), realCheckpointBefore);
      expect(await readIfPresent(realPrefs), realPrefsBefore);

      File('${root.path}/result.txt').writeAsStringSync(
        [
          'run=${root.path}',
          'A=${restoredA.outputPath}',
          'B=${restoredB.outputPath}',
          'C=${restoredC.outputPath}',
          'C_quality_source=completedPhotoOptions/photoOptions',
          'C_quality=${restoredC.completedPhotoOptions?.jpegQuality ?? restoredC.photoOptions?.jpegQuality}',
          'share_list_source=OutputExportService.filesFor',
          'share_list=${shareFiles.join(",")}',
          'details_reentry=$detailsReentry',
          'restore=in_process_rebuild',
          'batch=${state.lastCompletedRound!.stats.converted}',
        ].join('\n'),
      );
      stdout.writeln('B4_RUN_DIR=${root.path}');
    },
    skip: !samplesReady,
    timeout: const Timeout(Duration(minutes: 8)),
  );
}
