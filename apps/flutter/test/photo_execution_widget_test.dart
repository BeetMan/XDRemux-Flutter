import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_preview.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';

class RecordedGalleryBatchSave {
  final List<String> itemIds;
  final List<String?> albums;

  RecordedGalleryBatchSave(this.itemIds, this.albums);
}

class RecordedGallerySingleSave {
  final String itemId;
  final String? album;

  RecordedGallerySingleSave(this.itemId, this.album);
}

String logicalGalleryExportPath(String path) {
  final file = File(path);
  final parent = file.parent;
  final scratchName = parent.uri.pathSegments
      .where((part) => part.isNotEmpty)
      .lastOrNull;
  if (scratchName != null && scratchName.startsWith('.xdremux-gallery-')) {
    final name = file.uri.pathSegments.lastWhere((part) => part.isNotEmpty);
    return '${parent.parent.path}${Platform.pathSeparator}$name';
  }
  return path;
}

class RecordingGalleryDestination implements OutputExportDestination {
  @override
  final String operatingSystem = 'android';
  final calls = <String>[];
  final savedPaths = <String>[];
  final sharedFiles = <List<String>>[];
  final savedSizes = <int>[];
  final albums = <String?>[];
  bool failWrites = false;
  Completer<void>? firstVideoWrite;

  @override
  Future<bool> galleryPermission() async {
    calls.add('permission');
    return true;
  }

  Future<void> Function()? onImageWrite;

  @override
  Future<void> saveImage(String path, String? album) async {
    calls.add('image');
    if (onImageWrite != null) await onImageWrite!();
    if (failWrites) throw StateError('gallery write denied');
    savedPaths.add(logicalGalleryExportPath(path));
    savedSizes.add(File(path).lengthSync());
    albums.add(album);
  }

  @override
  Future<void> saveVideo(String path, String? album) async {
    calls.add('video');
    final pending = firstVideoWrite;
    if (pending != null) {
      firstVideoWrite = null;
      await pending.future;
    }
    if (failWrites) throw StateError('gallery write denied');
    savedPaths.add(logicalGalleryExportPath(path));
    savedSizes.add(File(path).lengthSync());
    albums.add(album);
  }

  @override
  Future<void> saveLivePhoto(String still, String movie) async {
    calls.add('live');
    if (failWrites) throw StateError('gallery write denied');
    savedPaths.addAll([
      logicalGalleryExportPath(still),
      logicalGalleryExportPath(movie),
    ]);
    savedSizes.addAll([File(still).lengthSync(), File(movie).lengthSync()]);
  }

  @override
  Future<void> share(List<String> paths, {required bool originals}) async {
    calls.add('share');
    sharedFiles.add(paths);
  }
}

class JpegSizeRecordingGalleryDestination extends RecordingGalleryDestination {
  final jpegSizes = <int>[];

  @override
  Future<void> saveImage(String path, String? album) async {
    if (path.endsWith('.jpg')) jpegSizes.add(File(path).lengthSync());
    await super.saveImage(path, album);
  }
}

final class GalleryTempFailureOverrides extends IOOverrides {
  GalleryTempFailureOverrides(this.failuresRemaining);

  int failuresRemaining;

  bool shouldFail(String? prefix) {
    if (failuresRemaining <= 0 ||
        prefix == null ||
        !prefix.contains('xdremux-gallery-')) {
      return false;
    }
    failuresRemaining -= 1;
    return true;
  }

  @override
  Directory createDirectory(String path) =>
      GalleryTempFailureDirectory(super.createDirectory(path), this);

  @override
  Directory getSystemTempDirectory() =>
      GalleryTempFailureDirectory(super.getSystemTempDirectory(), this);
}

class GalleryTempFailureDirectory implements Directory {
  final Directory inner;
  final GalleryTempFailureOverrides overrides;

  GalleryTempFailureDirectory(this.inner, this.overrides);

  @override
  String get path => inner.path;
  @override
  Uri get uri => inner.uri;
  @override
  bool get isAbsolute => inner.isAbsolute;
  @override
  Directory get absolute => inner.absolute;
  @override
  Directory get parent => inner.parent;
  @override
  Future<bool> exists() => inner.exists();
  @override
  bool existsSync() => inner.existsSync();
  @override
  Future<FileStat> stat() => inner.stat();
  @override
  FileStat statSync() => inner.statSync();
  @override
  Future<Directory> create({bool recursive = false}) =>
      inner.create(recursive: recursive);
  @override
  void createSync({bool recursive = false}) =>
      inner.createSync(recursive: recursive);
  @override
  Future<Directory> createTemp([String? prefix]) {
    if (overrides.shouldFail(prefix)) {
      return Future.error(
        FileSystemException('injected gallery temp failure', path),
      );
    }
    return inner.createTemp(prefix);
  }

  @override
  Directory createTempSync([String? prefix]) {
    if (overrides.shouldFail(prefix)) {
      throw FileSystemException('injected gallery temp failure', path);
    }
    return inner.createTempSync(prefix);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      inner.delete(recursive: recursive);
  @override
  void deleteSync({bool recursive = false}) =>
      inner.deleteSync(recursive: recursive);
  @override
  Future<Directory> rename(String newPath) => inner.rename(newPath);
  @override
  Directory renameSync(String newPath) => inner.renameSync(newPath);
  @override
  Future<String> resolveSymbolicLinks() => inner.resolveSymbolicLinks();
  @override
  String resolveSymbolicLinksSync() => inner.resolveSymbolicLinksSync();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => inner.list(recursive: recursive, followLinks: followLinks);
  @override
  List<FileSystemEntity> listSync({
    bool recursive = false,
    bool followLinks = true,
  }) => inner.listSync(recursive: recursive, followLinks: followLinks);
  @override
  Stream<FileSystemEvent> watch({
    int events = FileSystemEvent.all,
    bool recursive = false,
  }) => inner.watch(events: events, recursive: recursive);
}

final class SlowGalleryCopy extends IOOverrides {
  final arrived = Completer<void>();
  final release = Completer<void>();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('.motion.mp4') ? SlowCopyFile(file, this) : file;
  }
}

class SlowCopyFile implements File {
  final File file;
  final SlowGalleryCopy gate;

  SlowCopyFile(this.file, this.gate);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  String get path => file.path;
  @override
  Uri get uri => file.uri;
  @override
  File get absolute => file.absolute;
  @override
  Directory get parent => file.parent;
  @override
  bool existsSync() => file.existsSync();
  @override
  Future<bool> exists() => file.exists();
  @override
  int lengthSync() => file.lengthSync();
  @override
  Future<int> length() => file.length();
  @override
  String resolveSymbolicLinksSync() => file.resolveSymbolicLinksSync();
  @override
  Future<File> copy(String target) async {
    if (target.contains('.xdremux-gallery-')) {
      if (!gate.arrived.isCompleted) gate.arrived.complete();
      await gate.release.future;
    }
    return file.copy(target);
  }
}

class RecordingOutputExportService extends OutputExportService {
  RecordingOutputExportService(RecordingGalleryDestination destination)
    : super(destination: destination);

  final batches = <RecordedGalleryBatchSave>[];
  final singles = <RecordedGallerySingleSave>[];

  @override
  Future<GalleryExportBatchResult> saveBatch(
    Iterable<QueueItem> items, {
    String? Function(QueueItem)? albumFor,
  }) {
    final list = items.toList();
    batches.add(
      RecordedGalleryBatchSave(
        [for (final item in list) item.id],
        [for (final item in list) albumFor?.call(item)],
      ),
    );
    return super.saveBatch(list, albumFor: albumFor);
  }

  @override
  Future<GalleryExportResult> save(QueueItem item, {String? album}) {
    singles.add(RecordedGallerySingleSave(item.id, album));
    return super.save(item, album: album);
  }
}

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

  Future<void> pumpApp(
    WidgetTester tester,
    Directory temp, {
    OutputExportService? outputExportService,
    bool? mobileGalleryPlatformOverride,
  }) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    await tester.pumpWidget(
      XdRemuxApp(
        outputExportService: outputExportService,
        mobileGalleryPlatformOverride: mobileGalleryPlatformOverride,
      ),
    );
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
  }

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

  testWidgets(
    'Android background conversion advice is shown once per session',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-battery-');
      addTearDown(() => temp.deleteSync(recursive: true));
      SharedPreferences.setMockInitialValues({});
      const channel = MethodChannel('xdremux/battery');
      final calls = <String>[];
      var exempt = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        return exempt;
      });

      await pumpApp(tester, temp);
      final home = homeState(tester);
      await home.maybeShowBatteryPrompt();
      await tester.pumpAndSettle();
      expect(find.text('暂不'), findsNothing);

      exempt = false;
      final first = home.maybeShowBatteryPrompt();
      await tester.pumpAndSettle();
      await tester.tap(find.text('暂不'));
      await tester.pumpAndSettle();
      await first;

      final next = home.maybeShowBatteryPrompt();
      await tester.pumpAndSettle();
      expect(find.text('暂不'), findsNothing);
      await next;
      expect(calls, [
        'isIgnoringBatteryOptimizations',
        'isIgnoringBatteryOptimizations',
      ]);

      await tester.pumpWidget(const SizedBox.shrink());
      await pumpApp(tester, temp);
      final restarted = homeState(tester).maybeShowBatteryPrompt();
      await tester.pumpAndSettle();
      await tester.tap(find.text('耗电行为控制'));
      await tester.pumpAndSettle();
      await restarted;
      expect(calls.last, 'openOemBatterySettings');
    },
  );

  testWidgets(
    'preflight cancellation leaves queue state and output bytes untouched',
    (tester) async {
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
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final input = File('${inputDir.path}/cancel.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        final outputDir = Directory('${temp.path}/out')
          ..createSync(recursive: true);
        final existing = File('${outputDir.path}/cancel_iso.heic');
        await tester.runAsync(() => existing.writeAsBytes(const [9, 8, 7]));
        final beforeStatus = item.status;
        final beforeOutput = item.outputPath;
        final beforeOutputPlan = item.outputPlanStatus;
        final beforeRedo = item.redoPending;
        final beforeAdmission = item.admissionIssue;

        unawaited(state.startBatchConversion());
        for (var i = 0; i < 50 && !tester.any(find.byKey(const Key('preflight-dialog'))); i++) {
          await pumpReal(tester);
        }
        expect(find.byKey(const Key('preflight-dialog')), findsOneWidget);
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
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'production edit of a converted item snapshots the previous result for redo',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-redo-snapshot-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final input = File('${inputDir.path}/redo.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        unawaited(state.startBatchConversion());
        await waitForTerminal(
          tester,
          () => !state.isProcessing && state.lastCompletedRound != null,
        );
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final previousOutput = item.outputPath;
        expect(item.publishedOutputPaths, contains(previousOutput));

        expect(
          state.updatePhotoOptionsForItem(
            item.id,
            (options) => options.copyWith(outputTarget: OutputTarget.hdrJpeg),
          ),
          isTrue,
        );
        expect(item.status, QueueItemStatus.pending);
        expect(item.redoPending, isTrue);
        expect(item.hasRedoResult, isTrue);
        expect(item.redoResultPath, previousOutput);
        expect(resultOutputPathFor(item), previousOutput);
        expect(currentOutputFilePaths(item), [previousOutput]);
        expect(canUseOutputResult(item), isTrue);
        expect(item.outputPath, isNot(previousOutput));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'production scheduler converts only C, restores A/B, then batch finishes without touching C',
    (tester) async {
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
        // The file may still describe the start of the round. Restart after
        // the scheduler's final save, including the single published result.
        var saved = false;
        CheckpointService.pendingWritesForTesting.then((_) => saved = true);
        for (var i = 0; i < 100 && !saved; i++) {
          await pumpReal(tester);
        }
        expect(saved, isTrue, reason: 'checkpoint writes still pending');
        final persisted = Checkpoint.fromJsonl(
          checkpointFile.readAsStringSync(),
        );
        expect(
          persisted?.items
              .singleWhere((i) => i.inputPath == c.inputPath)
              .status,
          CheckpointItemStatus.converted,
        );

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
        for (
          var i = 0;
          i < 200 && restoredA.status != QueueItemStatus.running;
          i++
        ) {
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

  testWidgets(
    'reassessment after a default change keeps a completed Google export single-file',
    (tester) async {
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
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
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
        for (var i = 0; i < 80 && !tester.any(find.byKey(const Key('preflight-dialog'))); i++) {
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
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !appleStill.existsSync() || !appleMovie.existsSync(),
  );

  // ---------- Maintainer review regression tests (v1.5.0-b2-review-20261218) ----------

  const motionSampleDir = '../../../test-media/sources/oppo-motion-photos';
  final standardMotion = File('$motionSampleDir/标准 1x.jpg').absolute;
  final masterMotion = File('$motionSampleDir/大师 1x.jpg').absolute;
  final standardMotionStill = File(
    '$motionSampleDir/标准 1x.jpg_iso.heic',
  ).absolute;
  final standardMotionVideo = File(
    '$motionSampleDir/标准 1x.jpg_iso.motion.mp4',
  ).absolute;
  final standardMotionPrimary = File(
    '$motionSampleDir/标准 1x.jpg_iso.primary.mp4',
  ).absolute;

  testWidgets('restore refreshes legacy dual-stream metadata before planning', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('xdremux-legacy-split-');
    SharedPreferences.setMockInitialValues({});
    try {
      final item = QueueItem(
        id: 'legacy',
        inputPath: masterMotion.path,
        outputPath: '${temp.path}/out.heic',
        motionPhoto: const MotionPhotoSummary(
          kind: 'oppoLivePhoto',
          stillBytes: 1,
          videoBytes: 1,
          streamCount: 2,
        ),
        motionPhotoModeOverride: MotionPhotoMode.stillAndVideo,
      );
      final items = CheckpointService.createItemsFromQueue([item]);
      items.single.motionPhoto!.remove('hasSeparatePrimaryVideo');
      final checkpoint = Checkpoint(
        header: CheckpointHeader(
          configHash: '',
          totalJobs: 1,
          startedAt: DateTime.now(),
          appVersion: '0.4.8',
        ),
        items: items,
      );
      File(
        '${temp.path}/xdremux_checkpoint.jsonl',
      ).writeAsStringSync(checkpoint.toJsonl());
      await pumpApp(tester, temp);
      for (var i = 0; i < 80 && !tester.any(find.text('恢复')); i++) {
        await pumpReal(tester);
      }
      expect(find.text('恢复上次的队列？'), findsOneWidget);
      expect(find.text('待处理 1'), findsOneWidget);
      await tester.tap(find.text('恢复'));
      await tester.pump();
      final state = homeState(tester);
      await waitForTerminal(tester, () => state.queueItems.isNotEmpty);
      final restored = state.queueItems.single;
      expect(restored.status, QueueItemStatus.pending);
      expect(restored.motionPhoto!.videoBytes, greaterThan(1));
      expect(restored.motionPhoto!.hasSeparatePrimaryVideo, isFalse);
      expect(restored.motionPhotoModeOverride, MotionPhotoMode.stillAndVideo);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      temp.deleteSync(recursive: true);
    }
  }, skip: !masterMotion.existsSync());

  Future<bool> waitForDialog(
    WidgetTester tester, {
    int tenthsOfSecond = 100,
    Key key = const Key('preflight-dialog'),
  }) async {
    for (var i = 0; i < tenthsOfSecond; i++) {
      await pumpReal(tester);
      if (tester.any(find.byKey(key))) return true;
    }
    return tester.any(find.byKey(key));
  }

  Future<void> cancelDialog(WidgetTester tester) async {
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  }

  Future<void> confirmDialog(WidgetTester tester) async {
    final dialog = find.byKey(const Key('preflight-dialog'));
    final confirm = find.descendant(
      of: dialog,
      matching: find.byKey(const Key('preflight-confirm')),
    );
    await tester.tap(confirm);
    await tester.pump();
  }

  Future<void> waitRoundDone(
    WidgetTester tester,
    HomePageState state, {
    String? itemId,
  }) async {
    final previous = state.lastCompletedRound;
    await waitForTerminal(
      tester,
      () =>
          !state.isProcessing &&
          state.lastCompletedRound != null &&
          state.lastCompletedRound != previous &&
          (itemId == null || state.lastCompletedRound!.contains(itemId)),
    );
  }

  Future<void> pumpRoute(WidgetTester tester) async {
    if (!homeState(tester).isProcessing) {
      await tester.pumpAndSettle();
      return;
    }
    // The active progress indicator keeps animating after the route settles.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  Future<void> openDetails(WidgetTester tester, String fileName) async {
    final cardName = find.text(fileName).last;
    await tester.ensureVisible(cardName);
    await tester.tap(cardName);
    await pumpRoute(tester);
    expect(find.byType(PhotoDetailsSession), findsOneWidget);
  }

  Future<void> closeDetails(WidgetTester tester) async {
    final session = find.byType(PhotoDetailsSession);
    expect(session, findsOneWidget);
    await tester.tap(
      find.descendant(of: session, matching: find.byIcon(Icons.close)).first,
    );
    await pumpRoute(tester);
    expect(find.byType(PhotoDetailsSession), findsNothing);
  }

  testWidgets(
    'in-place skip uses the original and never claims a foreign target',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review1-reuse-'),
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
        final input = File('${inputDir.path}/cancel.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.converted);
        final output = File(item.outputPath);
        expect(output.existsSync(), isTrue);

        expect(item.publishedOutputPaths, isNotEmpty);

        final original = File('${inputDir.path}/already.heic');
        await tester.runAsync(() => output.copy(original.path));
        state.conversionConfig.skipExisting = false;
        await dropFiles(tester, [original.path], 2);
        final second = state.queueItems.last;
        state.conversionConfig.skipExisting = true;
        final foreign = File('${temp.path}/out/already_iso.heic');
        await tester.runAsync(() => oppoStill.copy(foreign.path));
        final previous = state.lastCompletedRound;
        unawaited(state.startBatchConversion());
        await waitForTerminal(
          tester,
          () => state.lastCompletedRound != previous && !state.isProcessing,
        );
        expect(second.status, QueueItemStatus.skippedExisting);
        expect(second.outputPath, second.inputPath);
        expect(second.actionUsesInput, isTrue);
        expect(second.publishedOutputPaths, isEmpty);
        expect(foreign.readAsBytesSync(), oppoStill.readAsBytesSync());
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'review1: genuinely reusable output skips without any dialog or rewrite',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review1-reuse-'),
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
        final input = File('${inputDir.path}/cancel.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.converted);
        final output = File(item.outputPath);
        expect(output.existsSync(), isTrue);
        final convertedBytes = await tester.runAsync(
          () => output.readAsBytes(),
        );
        expect(item.publishedOutputPaths, isNotEmpty);

        // Simulate the legitimate reuse state: the item is pending again (as
        // after restoring an interrupted round) while its own recorded,
        // verified output still occupies the target.
        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        item.finishedAt = null;

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.skippedExisting);
        expect(
          state.lastCompletedRound!.stats.skippedExisting,
          1,
          reason: 'a verified own output must reuse, not reconvert',
        );
        expect(
          await tester.runAsync(() => output.readAsBytes()),
          convertedBytes,
          reason: 'reuse must never rewrite the output',
        );

        // Cancelling the explicit-redo confirmation leaves the successful
        // terminal item untouched; no redo snapshot is consumed early.
        final redoTarget = output.path;
        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.skippedExisting);
        expect(item.redoPending, isFalse);
        expect(item.hasRedoResult, isFalse);

        // Confirming the same direct redo captures the old product before the
        // status reset, then the successful new product replaces that snapshot.
        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.converted);
        expect(state.lastCompletedRound!.stats.converted, 1);
        expect(item.outputPath, redoTarget);
        expect(item.redoPending, isFalse);
        expect(item.hasRedoResult, isFalse);
        expect(resultOutputPathFor(item), redoTarget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'direct redo keeps the captured result through cancel and execution failure',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-direct-redo-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final outputDir = Directory('${temp.path}/out');
      var outputWritable = true;
      Future<void> restoreOutputWritable() async {
        if (outputWritable) return;
        await Process.run('chmod', ['755', outputDir.path]);
        outputWritable = true;
      }

      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final input = File('${inputDir.path}/direct.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final previousOutput = item.outputPath;
        final previousBytes = await tester.runAsync(
          () => File(previousOutput).readAsBytes(),
        );

        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        var cancellable = false;
        for (var i = 0; i < 50; i++) {
          await pumpReal(tester, const Duration(milliseconds: 10));
          if (state.canCancelSingleItemRound(item.id)) {
            cancellable = true;
            break;
          }
        }
        expect(cancellable, isTrue);
        state.cancelSingleItemRound(item.id);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.cancelled);
        expect(item.redoPending, isTrue);
        expect(item.hasRedoResult, isTrue);
        expect(item.redoResultPath, previousOutput);
        expect(resultOutputPathFor(item), previousOutput);
        expect(canUseOutputResult(item), isTrue);
        expect(
          await tester.runAsync(() => File(previousOutput).readAsBytes()),
          previousBytes,
        );

        await tester.runAsync(() async {
          await restoreOutputWritable();
          final result = await Process.run('chmod', ['555', outputDir.path]);
          expect(result.exitCode, 0);
          outputWritable = false;
        });
        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.failed);
        expect(item.redoPending, isTrue);
        expect(item.hasRedoResult, isTrue);
        expect(item.redoResultPath, previousOutput);
        expect(resultOutputPathFor(item), previousOutput);
        expect(canUseOutputResult(item), isTrue);
        expect(
          await tester.runAsync(() => File(previousOutput).readAsBytes()),
          previousBytes,
          reason:
              'a failed redo must leave the captured previous product intact',
        );
      } finally {
        await tester.runAsync(restoreOutputWritable);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: (!oppoStill.existsSync() || Platform.isWindows),
  );

  testWidgets(
    'review1: invalid stale output requires confirmation and cancel preserves bytes',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review1-stale-'),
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
        final input = File('${inputDir.path}/cancel.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        final outputDir = Directory('${temp.path}/out')
          ..createSync(recursive: true);
        final stale = File('${outputDir.path}/cancel_iso.heic');
        await tester.runAsync(() => stale.writeAsBytes(const [1, 2, 3]));

        unawaited(state.startBatchConversion());
        expect(
          await waitForDialog(tester),
          isTrue,
          reason: 'a stale target must surface the overwrite confirmation',
        );
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.pending);
        expect(item.startedAt, isNull);
        expect(state.lastCompletedRound, isNull);
        expect(stale.readAsBytesSync(), const [1, 2, 3]);

        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.converted);
        expect(stale.lengthSync(), greaterThan(3));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'review1: skip-existing disabled never silently reuses an occupied target',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review1-skipoff-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final input = File('${inputDir.path}/cancel.heic');
        await tester.runAsync(() => oppoStill.copy(input.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);

        final state = homeState(tester);
        final item = state.queueItems.single;
        final outputDir = Directory('${temp.path}/out')
          ..createSync(recursive: true);
        final stale = File('${outputDir.path}/cancel_iso.heic');
        await tester.runAsync(() => stale.writeAsBytes(const [4, 5, 6]));

        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('覆盖'), findsWidgets);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.converted);
        expect(stale.lengthSync(), greaterThan(3));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  final androidFixtures =
      Platform.environment['XDREMUX_ANDROID_MOTION_FIXTURES'];
  testWidgets(
    'batch shows motion fallback and lossy consent beyond twelve overwrite rows',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-confirm-');
      final output = Directory('${temp.path}/out')..createSync();
      SharedPreferences.setMockInitialValues({
        'outputDirectory': output.path,
        'outputMode': 'apple',
        'motionPhotoDefaultMode': 'android',
        'androidMotionTarget': 'huawei',
        'motionFormat': 'jpeg',
        'skipExisting': true,
      });
      try {
        final inputs = [
          for (var i = 0; i < 12; i++)
            oppoStill.copySync('${temp.path}/still-$i.heic').path,
          File(
            '$androidFixtures/samsung/heif-ultrahdr-01.heic',
          ).copySync('${temp.path}/z-motion.heic').path,
        ];
        await pumpApp(tester, temp);
        await dropFiles(tester, inputs, 13);
        final state = homeState(tester);
        final old = [
          for (final item in state.queueItems)
            if (item.motionPhoto == null)
              File(item.outputPath)..writeAsStringSync('KEEP'),
        ];
        expect(old, hasLength(12));
        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('确认后将覆盖 12 项已有输出'), findsOneWidget);
        expect(find.textContaining('1 张动态照片将改用 Android 通用格式'), findsOneWidget);
        expect(find.textContaining('华为原生格式需要保留'), findsWidgets);
        expect(find.textContaining('有损转换 1 张动态照片'), findsOneWidget);
        expect(find.textContaining('1 张转为双层 HDR JPEG，保留增益图'), findsOneWidget);
        expect(find.textContaining('8 位 SDR JPEG'), findsNothing);
        await cancelDialog(tester);
        expect(state.lastCompletedRound, isNull);
        expect(output.listSync(), hasLength(12));
        expect(
          old.map((file) => file.readAsStringSync()),
          everyElement('KEEP'),
        );
        final motion = state.queueItems.singleWhere(
          (item) => item.motionPhoto != null,
        );
        unawaited(state.convertQueueItem(motion.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('1 张动态照片将改用 Android 通用格式'), findsOneWidget);
        expect(find.textContaining('华为 → Android 通用 JPEG'), findsWidgets);
        expect(find.textContaining('有损转换 1 张动态照片'), findsOneWidget);
        expect(find.textContaining('确认后将覆盖'), findsNothing);
        await confirmDialog(tester);
        await waitRoundDone(tester, state, itemId: motion.id);
        expect(
          motion.status,
          QueueItemStatus.converted,
          reason: motion.errorMessage,
        );
        expect(
          motion.completedAndroidMotion?.requiresFallbackConfirmation,
          isTrue,
        );
        expect(
          motion.completedAndroidMotion?.effectiveTarget,
          AndroidMotionTarget.standard,
        );
        expect(motion.completedAndroidMotion?.lossy, isTrue);
        expect(motion.completedAndroidMotion?.jpegGainMap, isTrue);
        expect(output.listSync(), hasLength(13));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        temp.deleteSync(recursive: true);
      }
    },
    skip: androidFixtures == null || !oppoStill.existsSync(),
  );

  testWidgets(
    'Android motion asks for HONOR fallback without a lossy prompt on every run',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('motion-honor-');
      final output = Directory('${temp.path}/out')..createSync();
      final input = File(
        '$androidFixtures/vivo/android-v1-sdr-01.jpg',
      ).copySync('${temp.path}/vivo.jpg');
      SharedPreferences.setMockInitialValues({
        'outputDirectory': output.path,
        'motionPhotoDefaultMode': 'android',
        'androidMotionTarget': 'honor',
      });
      try {
        await pumpApp(tester, temp);
        await dropFiles(tester, [input.path], 1);
        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.androidMotionPlan?.requiresFallbackConfirmation, isTrue);
        expect(item.androidMotionPlan?.lossy, isFalse);
        expect(find.textContaining('荣耀 动态照片'), findsOneWidget);
        unawaited(state.convertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.text('使用通用格式'), findsOneWidget);
        expect(find.textContaining('荣耀 → Android 通用 JPEG'), findsWidgets);
        expect(find.textContaining('有损转换'), findsNothing);
        await confirmDialog(tester);
        await waitRoundDone(tester, state, itemId: item.id);
        expect(item.status, QueueItemStatus.converted, reason: item.errorMessage);
        expect(item.completedAndroidMotion?.layout, 'android-standard');
        expect(find.text('荣耀 → Android 通用 JPEG'), findsOneWidget);
        final path = item.outputPath;
        expect(File(path).existsSync(), isTrue);
        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        expect(find.text('使用通用格式'), findsOneWidget);
        await cancelDialog(tester);
        expect(currentOutputFilePaths(item), [path]);
        expect(output.listSync(), hasLength(1));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        temp.deleteSync(recursive: true);
      }
    },
    skip: androidFixtures == null,
  );

  testWidgets(
    'Android motion recovers from an OPPO import refusal as a first conversion',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-admission-');
      final source = File(
        '$androidFixtures/samsung/heif-ultrahdr-01.heic',
      ).copySync('${temp.path}/samsung.heic');
      SharedPreferences.setMockInitialValues({
        'outputMode': 'oppo',
        'skipExisting': true,
      });
      try {
        await pumpApp(tester, temp);
        final drop = tester.widget<DragTarget<List<String>>>(
          find.byType(DragTarget<List<String>>),
        );
        drop.onAcceptWithDetails!(
          DragTargetDetails(data: [source.path], offset: Offset.zero),
        );
        const dialog = Key('import-issues');
        expect(await waitForDialog(tester, key: dialog), isTrue);
        final message = tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(dialog),
                matching: find.textContaining('samsung.heic'),
              ),
            )
            .data!;
        expect('当前设置无法应用于这张照片'.allMatches(message), hasLength(1));
        expect(message, contains('Android 动态照片'));
        expect(message, isNot(contains('mdat')));
        await tester.tap(find.text('知道了'));
        final state = homeState(tester);
        await waitForTerminal(tester, () => state.canEditQueue);
        final item = state.queueItems.single;
        expect(item.status, QueueItemStatus.failed);
        expect(
          state.setMotionPhotoModeForItem(item.id, MotionPhotoMode.android),
          isTrue,
        );
        await waitForTerminal(tester, () => !item.admissionCheckInProgress);
        expect(item.status, QueueItemStatus.pending);
        expect(item.admissionIssue, isNull);
        expect(item.redoPending, isFalse);
        expect(state.photoExecutionPlanForItem(item.id)?.forceRerun, isFalse);
        expect(item.outputPath, endsWith('samsung_MP.heic'));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        temp.deleteSync(recursive: true);
      }
    },
    skip: androidFixtures == null,
  );

  testWidgets(
    'Android motion queue remuxes a dual stream and confirms HEIC to HDR JPEG',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('android-motion-');
      final output = Directory('${temp.path}/out')..createSync();
      final original = File('${output.path}/oppo_MP.jpg')
        ..writeAsStringSync('KEEP');
      final oppo = File(
        '$androidFixtures/oppo/coloros16-dualstream-ultrahdr-02.jpg',
      ).copySync('${temp.path}/oppo.jpg');
      final samsung = File(
        '$androidFixtures/samsung/heif-ultrahdr-01.heic',
      ).copySync('${temp.path}/samsung.heic');
      SharedPreferences.setMockInitialValues({
        'outputDirectory': output.path,
        'outputMode': 'apple',
        'applePhotographicStyles3': true,
        'applePortrait': true,
        'motionPhotoDefaultMode': 'android',
        'androidMotionTarget': 'oppo',
        'jpegQuality': 89,
        'maxConcurrentJobs': 1,
      });
      try {
        await pumpApp(tester, temp);
        await dropFiles(tester, [oppo.path, samsung.path], 2);
        final state = homeState(tester);
        final dual = byStem(state)['oppo.jpg']!;
        final heic = byStem(state)['samsung.heic']!;
        expect(dual.status, QueueItemStatus.pending, reason: dual.errorMessage);
        expect(heic.status, QueueItemStatus.pending, reason: heic.errorMessage);
        expect(
          dual.androidMotionPlan?.omittedResources,
          contains('oppoPreviewVideo'),
        );
        expect(dual.outputPath, '${output.path}/oppo (2)_MP.jpg');
        expect(
          heic.androidMotionPlan?.effectiveTarget,
          AndroidMotionTarget.standard,
        );
        expect(heic.outputPath, '${output.path}/samsung_MP.heic');
        expect(heic.hasCustomPhotoSettings, isFalse);
        expect(find.text('Android 通用 动态照片 HEIC'), findsOneWidget);
        expect(find.text('OPPO 动态照片 JPEG'), findsOneWidget);

        state.setAndroidMotionOptionsForItem(
          dual.id,
          const AndroidMotionOptions(format: MotionFormat.heic),
        );
        await waitForTerminal(tester, () => !dual.admissionCheckInProgress);
        expect(dual.status, QueueItemStatus.failed);
        expect(dual.admissionIssue?.message, contains('JPEG'));
        expect(state.photoExecutionPlanForItem(dual.id)?.blockers, isNotEmpty);
        state.clearMotionPhotoModeOverrideForItem(dual.id);
        state.setAndroidMotionOptionsForItem(
          heic.id,
          const AndroidMotionOptions(
            target: AndroidMotionTarget.xiaomi,
            format: MotionFormat.jpeg,
          ),
        );
        await waitForTerminal(
          tester,
          () =>
              !dual.admissionCheckInProgress && !heic.admissionCheckInProgress,
        );
        expect(dual.status, QueueItemStatus.pending);
        expect(dual.redoPending, isFalse);
        expect(dual.hasRedoResult, isFalse);
        expect(heic.androidMotionPlan?.lossy, isTrue);
        expect(heic.androidMotionPlan?.jpegGainMap, isTrue);
        expect(heic.outputPath, '${output.path}/samsung_MP.jpg');
        expect(find.text('小米 动态照片 JPEG · HDR · 质量 89'), findsOneWidget);
        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        expect(find.textContaining('有损转换 1 张动态照片'), findsOneWidget);
        expect(find.textContaining('1 张转为双层 HDR JPEG，保留增益图'), findsOneWidget);
        expect(find.textContaining('8 位 SDR JPEG'), findsNothing);
        expect(find.textContaining('确认后将覆盖'), findsNothing);
        await cancelDialog(tester);
        expect(output.listSync(), hasLength(1));
        expect(heic.status, QueueItemStatus.pending);

        unawaited(state.startBatchConversion());
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(
          heic.status,
          QueueItemStatus.converted,
          reason: heic.errorMessage,
        );
        expect(
          dual.status,
          QueueItemStatus.converted,
          reason: dual.errorMessage,
        );
        expect(original.readAsStringSync(), 'KEEP');
        expect(output.listSync(), hasLength(3));
        expect(
          dual.completedAndroidMotion?.effectiveTarget,
          AndroidMotionTarget.oppo,
        );
        expect(dual.completedAndroidMotion?.lossy, isFalse);
        expect(dual.completedAndroidMotion?.jpegQuality, isNull);
        expect(
          heic.completedAndroidMotion?.effectiveTarget,
          AndroidMotionTarget.xiaomi,
        );
        expect(heic.completedAndroidMotion?.jpegQuality, 89);
        expect(heic.completedTarget, isNull);
        expect(heic.completedPhotoOptions, isNull);
        expect(heic.completedAndroidMotion?.lossy, isTrue);
        expect(heic.completedAndroidMotion?.jpegGainMap, isTrue);
        await tester.pumpAndSettle();
        expect(find.text('原片 · ISO HDR HEIC'), findsOneWidget);
        expect(find.textContaining('小米 动态照片 JPEG'), findsOneWidget);
        expect(find.textContaining('OPPO 动态照片 JPEG'), findsOneWidget);
        final destination = RecordingGalleryDestination();
        final exports = OutputExportService(destination: destination);
        for (final item in [dual, heic]) {
          expect(hasLivePhotoOutput(item), isFalse);
          expect(currentOutputFilePaths(item), [item.outputPath]);
          expect(item.publishedOutputPaths, [item.outputPath]);
          await tester.runAsync(() async {
            expect(await exports.filesFor(item), [item.outputPath]);
            await exports.share(item);
            await exports.save(item);
          });
        }
        expect(destination.savedPaths, [dual.outputPath, heic.outputPath]);
        expect(destination.sharedFiles, [
          [dual.outputPath],
          [heic.outputPath],
        ]);
        expect(destination.calls, isNot(contains('video')));
        expect(destination.calls, isNot(contains('live')));

        final previous = heic.outputPath;
        final oldBytes = File(previous).readAsBytesSync();
        state.setAndroidMotionOptionsForItem(
          heic.id,
          const AndroidMotionOptions(
            target: AndroidMotionTarget.oppo,
            format: MotionFormat.jpeg,
          ),
        );
        await waitForTerminal(tester, () => !heic.admissionCheckInProgress);
        expect(heic.outputPath, '${output.path}/samsung (2)_MP.jpg');
        expect(resultOutputPathFor(heic), previous);
        expect(currentOutputFilePaths(heic), [previous]);
        expect(previewOutputPath(heic), previous);
        expect(previewRequestFor(heic).previous, isTrue);
        unawaited(state.convertQueueItem(heic.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state, itemId: heic.id);
        expect(
          heic.status,
          QueueItemStatus.converted,
          reason: heic.errorMessage,
        );
        expect(
          heic.completedAndroidMotion?.effectiveTarget,
          AndroidMotionTarget.oppo,
        );
        expect(currentOutputFilePaths(heic), [heic.outputPath]);
        expect(previewOutputPath(heic), heic.outputPath);
        expect(previewRequestFor(heic).previous, isFalse);
        expect(heic.publishedOutputPaths, [previous, heic.outputPath]);
        expect(File(previous).readAsBytesSync(), oldBytes);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        temp.deleteSync(recursive: true);
      }
    },
    skip: androidFixtures == null,
  );

  testWidgets(
    'review2: same-name foreign live pair is never silently reused (flat output)',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review2-flat-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': true,
        'livePhotoBundle': false,
        'maxConcurrentJobs': 1,
      });
      try {
        // Queue one: convert 标准 1x.jpg as cancel.jpg into a valid flat
        // Live Photo pair, exactly the review reproduction.
        final in1 = Directory('${temp.path}/in1')..createSync(recursive: true);
        await tester.runAsync(
          () => standardMotion.copy('${in1.path}/cancel.jpg'),
        );
        await pumpApp(tester, temp);
        await dropFiles(tester, ['${in1.path}/cancel.jpg'], 1);
        var state = homeState(tester);
        var item = state.queueItems.single;
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.livePhotoPair,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final foreignStill = File('${temp.path}/out/cancel_iso.heic');
        final foreignMovie = File('${temp.path}/out/cancel_iso.mov');
        expect(foreignStill.existsSync(), isTrue);
        expect(foreignMovie.existsSync(), isTrue);
        final foreignStillBytes = await tester.runAsync(
          () => foreignStill.readAsBytes(),
        );
        final foreignMovieBytes = await tester.runAsync(
          () => foreignMovie.readAsBytes(),
        );

        // A fresh queue (fresh app-data directory, same output folder):
        // 大师 1x.jpg under the same input name must not inherit the pair.
        final in2 = Directory('${temp.path}/in2')..createSync(recursive: true);
        await tester.runAsync(
          () => masterMotion.copy('${in2.path}/cancel.jpg'),
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => '${temp.path}/appdata2',
            );
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpReal(tester, const Duration(milliseconds: 200));
        await tester.pumpWidget(const XdRemuxApp());
        await pumpReal(tester, const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        await dropFiles(tester, ['${in2.path}/cancel.jpg'], 1);
        state = homeState(tester);
        item = state.queueItems.single;
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.livePhotoPair,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.startBatchConversion());
        expect(
          await waitForDialog(tester),
          isTrue,
          reason:
              'a same-name pair of unknown provenance must require '
              'overwrite confirmation instead of silent reuse',
        );
        expect(find.textContaining('覆盖'), findsWidgets);
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.pending);
        expect(item.publishedOutputPaths, isEmpty);
        expect(
          await tester.runAsync(() => foreignStill.readAsBytes()),
          foreignStillBytes,
          reason: 'cancelling must leave the old pair intact',
        );
        expect(
          await tester.runAsync(() => foreignMovie.readAsBytes()),
          foreignMovieBytes,
        );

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
          await tester.runAsync(() => foreignStill.readAsBytes()),
          isNot(foreignStillBytes),
          reason: 'after confirmation the pair is rebuilt from the new source',
        );
        expect(item.publishedOutputPaths, isNotEmpty);
        expect(hasLivePhotoOutput(item), isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: (!standardMotion.existsSync() || !masterMotion.existsSync()),
  );

  testWidgets(
    'review2: same-name foreign live pair is never silently reused (.pvt bundle)',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review2-pvt-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': true,
        'livePhotoBundle': true,
        'maxConcurrentJobs': 1,
      });
      try {
        final in1 = Directory('${temp.path}/in1')..createSync(recursive: true);
        await tester.runAsync(
          () => standardMotion.copy('${in1.path}/cancel.jpg'),
        );
        await pumpApp(tester, temp);
        await dropFiles(tester, ['${in1.path}/cancel.jpg'], 1);
        var state = homeState(tester);
        var item = state.queueItems.single;
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.livePhotoPair,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final bundle = Directory('${temp.path}/out/cancel_iso.pvt');
        expect(bundle.existsSync(), isTrue);
        final foreignStill = File('${bundle.path}/cancel_iso.heic');
        final foreignMovie = File('${bundle.path}/cancel_iso.mov');
        expect(foreignStill.existsSync(), isTrue);
        expect(foreignMovie.existsSync(), isTrue);
        final foreignStillBytes = await tester.runAsync(
          () => foreignStill.readAsBytes(),
        );

        final in2 = Directory('${temp.path}/in2')..createSync(recursive: true);
        await tester.runAsync(
          () => masterMotion.copy('${in2.path}/cancel.jpg'),
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => '${temp.path}/appdata2',
            );
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpReal(tester, const Duration(milliseconds: 200));
        await tester.pumpWidget(const XdRemuxApp());
        await pumpReal(tester, const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        await dropFiles(tester, ['${in2.path}/cancel.jpg'], 1);
        state = homeState(tester);
        item = state.queueItems.single;
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.livePhotoPair,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.startBatchConversion());
        expect(
          await waitForDialog(tester),
          isTrue,
          reason: 'bundled foreign pairs must not silently reuse either',
        );
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.pending);
        expect(item.publishedOutputPaths, isEmpty);
        expect(
          await tester.runAsync(() => foreignStill.readAsBytes()),
          foreignStillBytes,
        );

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
          await tester.runAsync(() => foreignStill.readAsBytes()),
          isNot(foreignStillBytes),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: (!standardMotion.existsSync() || !masterMotion.existsSync()),
  );

  testWidgets(
    'review2: split mode never silently reuses same-name stale videos',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review2-split-'),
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
        await tester.runAsync(
          () => masterMotion.copy('${inputDir.path}/cancel.jpg'),
        );
        // Foreign artifacts from a different source occupy every target path.
        final outputDir = Directory('${temp.path}/out')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await standardMotionStill.copy('${outputDir.path}/cancel_iso.heic');
          await standardMotionVideo.copy(
            '${outputDir.path}/cancel_iso.motion.mp4',
          );
          await standardMotionPrimary.copy(
            '${outputDir.path}/cancel_iso.primary.mp4',
          );
        });
        final foreignSizes = {
          for (final name in [
            'cancel_iso.heic',
            'cancel_iso.motion.mp4',
            'cancel_iso.primary.mp4',
          ])
            name: File('${outputDir.path}/$name').lengthSync(),
        };

        await pumpApp(tester, temp);
        await dropFiles(tester, ['${inputDir.path}/cancel.jpg'], 1);
        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.startBatchConversion());
        expect(
          await waitForDialog(tester),
          isTrue,
          reason: 'foreign split artifacts must require confirmation',
        );
        await cancelDialog(tester);
        expect(item.status, QueueItemStatus.pending);
        expect(item.publishedOutputPaths, isEmpty);
        for (final entry in foreignSizes.entries) {
          expect(
            File('${outputDir.path}/${entry.key}').lengthSync(),
            entry.value,
            reason: 'cancel must leave foreign artifacts intact',
          );
        }
        final primary = File('${outputDir.path}/cancel_iso.primary.mp4');
        expect(item.motionPhoto!.isDualStream, isTrue);
        expect(item.motionPhoto!.hasSeparatePrimaryVideo, isFalse);
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(
          primary.readAsBytesSync(),
          standardMotionPrimary.readAsBytesSync(),
        );
        expect(
          item.publishedOutputPaths,
          unorderedEquals([
            '${outputDir.path}/cancel_iso.heic',
            '${outputDir.path}/cancel_iso.motion.mp4',
          ]),
        );
        primary.deleteSync();
        item.status = QueueItemStatus.pending;
        item.redoPending = false;
        final previous = state.lastCompletedRound;
        unawaited(state.startBatchConversion());
        await waitForTerminal(
          tester,
          () => state.lastCompletedRound != previous && !state.isProcessing,
        );
        expect(item.status, QueueItemStatus.skippedExisting);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip:
        (!masterMotion.existsSync() ||
        !standardMotionStill.existsSync() ||
        !standardMotionVideo.existsSync() ||
        !standardMotionPrimary.existsSync()),
  );

  testWidgets(
    'review3: split export failure stays retryable and retry records written videos',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review3-export-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(
          () => masterMotion.copy('${inputDir.path}/cancel.jpg'),
        );
        final outputDir = Directory('${temp.path}/out')
          ..createSync(recursive: true);
        final previousStill = File('${outputDir.path}/cancel_iso.heic');
        previousStill.writeAsStringSync('KEEP');
        // An incompatible video target must also roll back the still.
        Directory('${outputDir.path}/cancel_iso.motion.mp4').createSync();

        await pumpApp(tester, temp);
        await dropFiles(tester, ['${inputDir.path}/cancel.jpg'], 1);
        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.failed,
          reason: 'an incomplete video export must not count as success',
        );
        expect(item.errorMessage, contains('视频'));
        expect(previousStill.readAsBytesSync(), 'KEEP'.codeUnits);
        expect(item.publishedOutputPaths, isEmpty);
        final failedRound = state.lastCompletedRound!;
        expect(failedRound.stats.converted, 0);
        expect(failedRound.stats.failed, 1);
        expect(
          item.publishedOutputPaths,
          isNot(contains('${outputDir.path}/cancel_iso.motion.mp4')),
          reason: 'a directory must never be published as a written video',
        );
        expect(
          item.publishedOutputPaths.where(
            (path) =>
                path.endsWith('.motion.mp4') || path.endsWith('.primary.mp4'),
          ),
          isEmpty,
        );

        // Retry after clearing the obstruction: the item is still retryable
        // and the videos land under their canonical names.
        await tester.runAsync(
          () => Directory(
            '${outputDir.path}/cancel_iso.motion.mp4',
          ).delete(recursive: true),
        );
        unawaited(state.convertQueueItem(item.id));
        await waitForTerminal(
          tester,
          () => state.lastCompletedRound != failedRound && !state.isProcessing,
        );
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(state.lastCompletedRound!.stats.converted, 1);
        final motion = File('${outputDir.path}/cancel_iso.motion.mp4');
        expect(motion.existsSync(), isTrue);
        // The records must list exactly the videos the extraction wrote —
        // no more, no less. Whatever the split offers for this input must
        // appear; phantom paths must not.
        final publishedVideos = item.publishedOutputPaths
            .where(
              (path) =>
                  path.endsWith('.motion.mp4') || path.endsWith('.primary.mp4'),
            )
            .toList();
        expect(publishedVideos, isNotEmpty);
        for (final video in publishedVideos) {
          expect(
            File(video).existsSync(),
            isTrue,
            reason: 'published video $video must exist on disk',
          );
          expect(
            FileSystemEntity.typeSync(video),
            FileSystemEntityType.file,
            reason: 'published video $video must be a regular file',
          );
        }
        expect(
          item.publishedOutputPaths,
          contains('${outputDir.path}/cancel_iso.motion.mp4'),
          reason: 'records must list the actually written video paths',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !masterMotion.existsSync(),
  );

  testWidgets(
    'review4: conversion publishes split videos without gallery access when auto-save is off',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-review4-gallery-off-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final galMethods = <String>[];
      const galChannel = MethodChannel('gal');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(galChannel, (call) async {
        galMethods.add(call.method);
        if (call.method == 'hasAccess' || call.method == 'requestAccess') {
          return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(galChannel, null));
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(
          () => masterMotion.copy('${inputDir.path}/gallery.jpg'),
        );
        Directory('${temp.path}/out').createSync(recursive: true);

        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, ['${inputDir.path}/gallery.jpg'], 1);
        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
        for (var i = 0; i < 50 && item.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        final writtenVideos = item.publishedOutputPaths
            .where(
              (path) =>
                  path.endsWith('.motion.mp4') || path.endsWith('.primary.mp4'),
            )
            .toList();
        expect(writtenVideos, isNotEmpty);
        final bytesBefore = {
          for (final path in writtenVideos) path: File(path).lengthSync(),
        };
        final publishedBefore = List<String>.of(item.publishedOutputPaths);

        expect(
          galMethods,
          isEmpty,
          reason:
              'conversion must only publish disk files; gallery access belongs to export',
        );
        expect(exportService.batches, isEmpty);
        expect(exportService.singles, isEmpty);
        expect(item.errorMessage, isNull);

        final expectedExportPaths = currentOutputFilePaths(item);
        unawaited(state.saveOutputForItem(item));
        await waitForTerminal(
          tester,
          () => destination.savedPaths.length >= expectedExportPaths.length,
          tenthsOfSecond: 100,
        );
        expect(exportService.singles, hasLength(1));
        expect(exportService.singles.single.itemId, item.id);
        expect(exportService.batches, isEmpty);
        expect(galMethods, isEmpty);
        expect(
          destination.savedPaths,
          expectedExportPaths,
          reason:
              'manual export must submit the still and each actual split video exactly once',
        );
        expect(
          destination.calls.where((call) => call == 'permission'),
          hasLength(1),
        );
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: 'gallery export must never fail a finished conversion',
        );
        for (final entry in bytesBefore.entries) {
          expect(
            File(entry.key).existsSync(),
            isTrue,
            reason: 'finished video ${entry.key} must be kept',
          );
          expect(File(entry.key).lengthSync(), entry.value);
        }
        expect(
          item.publishedOutputPaths,
          publishedBefore,
          reason: 'gallery handling must not rewrite publication records',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !masterMotion.existsSync(),
  );

  Future<void> exerciseGalleryRounds(
    WidgetTester tester, {
    required Future<void> Function(
      HomePageState,
      QueueItem,
      QueueItem,
      RecordingGalleryDestination,
      RecordingOutputExportService,
      List<String>,
    )
    verify,
  }) async {
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-review4-gallery-auto-'),
    ))!;
    SharedPreferences.setMockInitialValues({
      'outputDirectory': '${temp.path}/out',
      'outputMode': 'apple',
      'outputContainer': 'heic',
      'skipExisting': false,
      'maxConcurrentJobs': 1,
    });
    final destination = RecordingGalleryDestination();
    final exportService = RecordingOutputExportService(destination);
    final galMethods = <String>[];
    const galChannel = MethodChannel('gal');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(galChannel, (call) async {
      galMethods.add(call.method);
      if (call.method == 'hasAccess' || call.method == 'requestAccess') {
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(galChannel, null));
    try {
      final inputDir = Directory('${temp.path}/in')
        ..createSync(recursive: true);
      await tester.runAsync(() async {
        await masterMotion.copy('${inputDir.path}/single.jpg');
        await masterMotion.copy('${inputDir.path}/batch.jpg');
      });
      Directory('${temp.path}/out').createSync(recursive: true);

      await pumpApp(
        tester,
        temp,
        outputExportService: exportService,
        mobileGalleryPlatformOverride: true,
      );
      await dropFiles(tester, [
        '${inputDir.path}/single.jpg',
        '${inputDir.path}/batch.jpg',
      ], 2);
      final state = homeState(tester);
      state.conversionConfig.autoSaveToGallery = true;
      state.conversionConfig.categorizeOutputByMode = true;
      final first = state.queueItems.firstWhere(
        (item) => item.fileName == 'single.jpg',
      );
      final second = state.queueItems.firstWhere(
        (item) => item.fileName == 'batch.jpg',
      );
      for (final item in [first, second]) {
        item.captureModeFolderName = 'Portrait';
        expect(item.motionPhoto, isNotNull);
        expect(
          state.setMotionPhotoModeForItem(
            item.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
      }
      for (
        var i = 0;
        i < 80 && state.queueItems.any((item) => item.admissionCheckInProgress);
        i++
      ) {
        await pumpReal(tester);
      }

      await verify(
        state,
        first,
        second,
        destination,
        exportService,
        galMethods,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
      );
    }
  }

  testWidgets(
    'auto-save runs once after single and batch rounds and preserves files on failure',
    (tester) => exerciseGalleryRounds(
      tester,
      verify: (state, first, second, destination, exportService, galMethods) async {
        unawaited(state.convertQueueItem(first.id));
        await waitRoundDone(tester, state, itemId: first.id);
        expect(
          first.status,
          QueueItemStatus.converted,
          reason: first.errorMessage,
        );
        final firstExpectedPaths = currentOutputFilePaths(first);
        await waitForTerminal(
          tester,
          () =>
              exportService.batches.isNotEmpty &&
              destination.savedPaths.length >= firstExpectedPaths.length,
          tenthsOfSecond: 100,
        );
        expect(exportService.batches, hasLength(1));
        expect(exportService.batches[0].itemIds, [first.id]);
        expect(exportService.batches[0].albums, ['Portrait']);
        expect(
          destination.savedPaths,
          firstExpectedPaths,
          reason:
              'single-round auto-save must submit the still and each actual split video exactly once',
        );
        expect(
          destination.albums,
          List<String?>.filled(firstExpectedPaths.length, 'Portrait'),
        );
        final savedAfterFirst = List<String>.of(destination.savedPaths);

        destination.failWrites = true;
        final secondVideosBefore = <String, int>{};
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, itemId: second.id);
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        await waitForTerminal(
          tester,
          () =>
              exportService.batches.length >= 2 &&
              destination.calls.where((call) => call == 'permission').length >=
                  2,
          tenthsOfSecond: 100,
        );
        final publishedBefore = List<String>.of(second.publishedOutputPaths);
        for (final path in second.publishedOutputPaths.where(
          (path) => path.endsWith('.mp4'),
        )) {
          secondVideosBefore[path] = File(path).lengthSync();
        }
        await pumpReal(tester);

        expect(exportService.batches, hasLength(2));
        expect(exportService.batches[1].itemIds, [second.id]);
        expect(exportService.batches[1].albums, ['Portrait']);
        expect(
          destination.savedPaths,
          savedAfterFirst,
          reason:
              'the injected gallery failure must not duplicate or remove media writes',
        );
        expect(
          galMethods,
          isEmpty,
          reason:
              'both automatic saves must use the unified export service, never Gal directly',
        );
        expect(second.errorMessage, isNull);
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: 'a gallery write failure must not rewrite conversion state',
        );
        expect(
          second.publishedOutputPaths,
          containsAll(publishedBefore),
          reason: 'gallery failure must not rewrite publication records',
        );
        for (final entry in secondVideosBefore.entries) {
          expect(File(entry.key).existsSync(), isTrue);
          expect(File(entry.key).lengthSync(), entry.value);
        }
        expect(find.textContaining('未完整保存'), findsWidgets);
      },
    ),
    skip: !masterMotion.existsSync(),
  );

  for (final failFirst in [false, true]) {
    testWidgets(
      'batch auto-save waits for a slow single video (failed: $failFirst)',
      (tester) => exerciseGalleryRounds(
        tester,
        verify:
            (
              state,
              first,
              second,
              destination,
              exportService,
              galMethods,
            ) async {
              final gate = Completer<void>();
              destination.firstVideoWrite = gate;
              addTearDown(() {
                if (!gate.isCompleted) gate.complete();
              });
              unawaited(state.convertQueueItem(first.id));
              await waitRoundDone(tester, state, itemId: first.id);
              await waitForTerminal(
                tester,
                () => destination.calls.contains('video'),
              );
              expect(state.canEditQueue, isTrue);
              final firstPaths = currentOutputFilePaths(first);
              expect(firstPaths, hasLength(2));

              unawaited(state.startBatchConversion());
              await waitRoundDone(tester, state, itemId: second.id);
              expect(second.status, QueueItemStatus.converted);
              expect(exportService.batches, hasLength(1));
              final secondPaths = currentOutputFilePaths(second);
              expect(secondPaths, hasLength(2));
              // The pending save must keep the original album and published paths.
              state.conversionConfig.categorizeOutputByMode = false;
              second.outputPath = '${second.outputPath}.next';
              second.completedMotionPhotoMode = MotionPhotoMode.still;
              second.publishedOutputPaths.clear();
              if (failFirst) {
                gate.completeError(StateError('first video unavailable'));
              } else {
                gate.complete();
              }
              await waitForTerminal(
                tester,
                () =>
                    destination.calls.where((call) => call == 'video').length ==
                    2,
                tenthsOfSecond: 100,
              );
              expect(exportService.batches.map((batch) => batch.itemIds), [
                [first.id],
                [second.id],
              ]);
              expect(destination.savedPaths, [
                firstPaths.first,
                if (!failFirst) firstPaths.last,
                ...secondPaths,
              ]);
              expect(destination.albums, everyElement('Portrait'));
              expect(first.status, QueueItemStatus.converted);
              expect(galMethods, isEmpty);
            },
      ),
      skip: !masterMotion.existsSync(),
    );
  }

  testWidgets(
    'manual gallery save freezes a .pvt pair outside the replaceable bundle',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-gallery-pvt-freeze-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final gate = Completer<void>();
      destination.firstVideoWrite = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        final outDir = Directory('${temp.path}/out')..createSync();
        final bundle = Directory('${outDir.path}/photo_iso.pvt')..createSync();
        final bundledStill = File('${bundle.path}/photo_iso.heic');
        final bundledMovie = File('${bundle.path}/photo_iso.mov');
        await tester.runAsync(() async {
          await appleStill.copy('${inputDir.path}/photo.heic');
          await appleMovie.copy('${inputDir.path}/photo.mov');
          await appleStill.copy(bundledStill.path);
          await appleMovie.copy(bundledMovie.path);
          await File('${bundle.path}/metadata.plist').writeAsString('<plist version="1.0"><dict><key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict></plist>');
        });
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/photo.heic',
          '${inputDir.path}/photo.mov',
        ], 1);
        final item = homeState(tester).queueItems.single;
        expect(item.hasAppleLivePair, isTrue);
        item.status = QueueItemStatus.converted;
        item.outputPath = bundledStill.path;
        item.appleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
        item.completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
        item.publishedOutputPaths.addAll([
          bundledStill.path,
          bundledMovie.path,
        ]);
        final expectedSizes = [
          bundledStill.lengthSync(),
          bundledMovie.lengthSync(),
        ];

        // The private snapshot copies only the two published paths. A second
        // movie in the original bundle must block saving before it is omitted.
        final extra = bundledMovie.copySync('${bundle.path}/second.mov');
        var firstDone = false;
        unawaited(
          homeState(tester).saveOutputForItem(item).whenComplete(() {
            firstDone = true;
          }),
        );
        await waitForTerminal(
          tester,
          () => firstDone || destination.calls.isNotEmpty,
          tenthsOfSecond: 100,
        );
        expect(destination.calls, isEmpty);
        extra.deleteSync();
        File('${bundle.path}/._photo_iso.mov').writeAsStringSync('hidden');

        unawaited(homeState(tester).saveOutputForItem(item));
        await waitForTerminal(
          tester,
          () => destination.calls.contains('video'),
          tenthsOfSecond: 100,
        );
        await tester.runAsync(() => bundle.delete(recursive: true));
        gate.complete();
        await waitForTerminal(
          tester,
          () => destination.savedSizes.length >= 2,
          tenthsOfSecond: 100,
        );
        expect(destination.savedSizes, expectedSizes);
        expect(exportService.singles, hasLength(1));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !appleStill.existsSync() || !appleMovie.existsSync(),
  );

  testWidgets('details entry refreshes a repaired output directory once', (
    tester,
  ) async {
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-repair-plan-'),
    ))!;
    final target = File('${temp.path}/out')..writeAsStringSync('obstacle');
    SharedPreferences.setMockInitialValues({
      'outputDirectory': target.path,
      'outputMode': 'apple',
      'outputContainer': 'heic',
      'skipExisting': false,
    });
    try {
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

  List<Directory> galleryScratchDirs(String root) => Directory(root)
      .listSync(recursive: true)
      .whereType<Directory>()
      .where(
        (dir) => dir.uri.pathSegments.any(
          (part) => part.startsWith('.xdremux-gallery-'),
        ),
      )
      .toList();

  // A recorded gallery write precedes the asynchronous snapshot deletion.
  Future<void> waitForGalleryCleanup(WidgetTester tester, String root) =>
      waitForTerminal(
        tester,
        () => galleryScratchDirs(root).isEmpty,
        tenthsOfSecond: 100,
      );

  testWidgets(
    'batch gallery registration freezes later JPEGs while the first video copies',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-gallery-batch-freeze-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final destination = JpegSizeRecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final importGate = Completer<void>();
      destination.firstVideoWrite = importGate;
      addTearDown(() {
        if (!importGate.isCompleted) importGate.complete();
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await masterMotion.copy('${inputDir.path}/single.jpg');
          await appleStill.copy('${inputDir.path}/batch.heic');
          await appleMovie.copy('${inputDir.path}/batch.mov');
        });
        Directory('${temp.path}/out').createSync(recursive: true);
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/single.jpg',
          '${inputDir.path}/batch.heic',
          '${inputDir.path}/batch.mov',
        ], 2);
        final state = homeState(tester);
        state.conversionConfig.autoSaveToGallery = true;
        final first = state.queueItems.firstWhere(
          (item) => item.fileName == 'single.jpg',
        );
        final second = state.queueItems.firstWhere(
          (item) => item.fileName == 'batch.heic',
        );
        expect(
          state.setMotionPhotoModeForItem(
            first.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
        expect(
          state.setAppleLivePhotoModeForItem(
            second.id,
            AppleLivePhotoMode.googleJpeg,
          ),
          isTrue,
        );
        expect(
          state.updatePhotoOptionsForItem(
            second.id,
            (o) =>
                o.copyWith(outputTarget: OutputTarget.hdrJpeg, jpegQuality: 95),
          ),
          isTrue,
        );
        for (
          var i = 0;
          i < 80 &&
              state.queueItems.any((item) => item.admissionCheckInProgress);
          i++
        ) {
          await pumpReal(tester);
        }

        final slowCopy = SlowGalleryCopy();
        IOOverrides.global = slowCopy;
        addTearDown(() {
          IOOverrides.global = null;
          if (!slowCopy.release.isCompleted) slowCopy.release.complete();
        });
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, itemId: second.id);
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        await waitForTerminal(tester, () => slowCopy.arrived.isCompleted);

        final oldPath = second.outputPath;
        final oldSize = File(oldPath).lengthSync();
        final previousRound = state.lastCompletedRound;
        expect(
          state.updatePhotoOptionsForItem(
            second.id,
            (o) => o.copyWith(jpegQuality: 55),
          ),
          isTrue,
        );
        await waitForTerminal(tester, () => !second.admissionCheckInProgress);
        unawaited(state.reconvertQueueItem(second.id));
        for (
          var i = 0;
          i < 80 && state.lastCompletedRound == previousRound;
          i++
        ) {
          await pumpReal(tester);
          await confirmPreflightIfShown(tester);
        }
        expect(
          state.lastCompletedRound,
          previousRound,
          reason: 'the conflicting redo must wait for the registered copy',
        );
        slowCopy.release.complete();
        await waitForTerminal(
          tester,
          () =>
              !state.isProcessing && state.lastCompletedRound != previousRound,
        );
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        expect(second.outputPath, oldPath);
        final newSize = File(oldPath).lengthSync();
        expect(oldSize, isNot(newSize));
        importGate.complete();
        await waitForTerminal(
          tester,
          () => destination.jpegSizes.length == 2,
          tenthsOfSecond: 100,
        );
        expect(destination.jpegSizes, [oldSize, newSize]);
        await waitForGalleryCleanup(tester, '${temp.path}/out');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip:
        !masterMotion.existsSync() ||
        !appleStill.existsSync() ||
        !appleMovie.existsSync(),
  );

  testWidgets(
    'batch gallery save reports a snapshot temp failure and continues',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-gallery-temp-failure-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await oppoStill.copy('${inputDir.path}/fail.heic');
          await oppoStill.copy('${inputDir.path}/ok.heic');
        });
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/fail.heic',
          '${inputDir.path}/ok.heic',
        ], 2);
        final state = homeState(tester);
        state.conversionConfig.autoSaveToGallery = true;
        final first = state.queueItems.firstWhere(
          (item) => item.fileName == 'fail.heic',
        );
        final second = state.queueItems.firstWhere(
          (item) => item.fileName == 'ok.heic',
        );

        final overrides = GalleryTempFailureOverrides(2);
        IOOverrides.global = overrides;
        addTearDown(() => IOOverrides.global = null);
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, itemId: second.id);
        expect(
          first.status,
          QueueItemStatus.converted,
          reason: first.errorMessage,
        );
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        await waitForTerminal(
          tester,
          () =>
              exportService.batches.isNotEmpty &&
              destination.savedPaths.isNotEmpty,
          tenthsOfSecond: 100,
        );
        var snapshotErrorShown = false;
        for (var i = 0; i < 100 && !snapshotErrorShown; i++) {
          await pumpReal(tester);
          await tester.pump(const Duration(seconds: 1));
          snapshotErrorShown = tester.any(find.textContaining('无法创建图库快照'));
        }
        expect(snapshotErrorShown, isTrue);

        expect(exportService.batches, hasLength(1));
        expect(exportService.batches.single.itemIds, [second.id]);
        expect(destination.savedPaths, [second.outputPath]);
        expect(overrides.failuresRemaining, 0);
        expect(find.textContaining('1 项完整保存'), findsWidgets);
        expect(find.textContaining('1 项未完整保存'), findsWidgets);
        expect(find.textContaining('无法创建图库快照'), findsWidgets);
        expect(galleryScratchDirs('${temp.path}/out'), isEmpty);
        expect(first.errorMessage, isNull);
        expect(second.errorMessage, isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  testWidgets(
    'queued gallery writes keep both versions when a redo replaces the same JPEG',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-gallery-versions-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final gate = Completer<void>();
      destination.firstVideoWrite = gate;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await masterMotion.copy('${inputDir.path}/single.jpg');
          await appleStill.copy('${inputDir.path}/batch.heic');
          await appleMovie.copy('${inputDir.path}/batch.mov');
        });
        Directory('${temp.path}/out').createSync(recursive: true);
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/single.jpg',
          '${inputDir.path}/batch.heic',
          '${inputDir.path}/batch.mov',
        ], 2);
        final state = homeState(tester);
        state.conversionConfig.autoSaveToGallery = true;
        state.conversionConfig.categorizeOutputByMode = true;
        final first = state.queueItems.firstWhere(
          (item) => item.fileName == 'single.jpg',
        );
        final second = state.queueItems.firstWhere(
          (item) => item.fileName == 'batch.heic',
        );
        first.captureModeFolderName = 'Portrait';
        expect(
          state.setMotionPhotoModeForItem(
            first.id,
            MotionPhotoMode.stillAndVideo,
          ),
          isTrue,
        );
        for (var i = 0; i < 80 && first.admissionCheckInProgress; i++) {
          await pumpReal(tester);
        }

        unawaited(state.convertQueueItem(first.id));
        await waitRoundDone(tester, state, itemId: first.id);
        expect(
          first.status,
          QueueItemStatus.converted,
          reason: first.errorMessage,
        );
        await waitForTerminal(
          tester,
          () => destination.calls.contains('video'),
          tenthsOfSecond: 100,
        );
        expect(state.canEditQueue, isTrue);
        expect(
          state.setAppleLivePhotoModeForItem(
            second.id,
            AppleLivePhotoMode.googleJpeg,
          ),
          isTrue,
        );
        expect(
          state.updatePhotoOptionsForItem(
            second.id,
            (options) => options.copyWith(
              outputTarget: OutputTarget.hdrJpeg,
              jpegQuality: 95,
            ),
          ),
          isTrue,
        );
        await waitForTerminal(tester, () => !second.admissionCheckInProgress);
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, itemId: second.id);
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );

        final outputPath = second.outputPath;
        final oldSize = File(outputPath).lengthSync();
        final previousRound = state.lastCompletedRound;
        expect(
          state.updatePhotoOptionsForItem(
            second.id,
            (options) => options.copyWith(jpegQuality: 55),
          ),
          isTrue,
        );
        await waitForTerminal(tester, () => !second.admissionCheckInProgress);
        unawaited(state.reconvertQueueItem(second.id));
        await waitForTerminal(
          tester,
          () =>
              !state.isProcessing && state.lastCompletedRound != previousRound,
        );
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        expect(second.outputPath, outputPath);
        final newSize = File(outputPath).lengthSync();
        expect(newSize, isNot(oldSize));

        gate.complete();
        int jpegSaveCount() => destination.savedPaths
            .where((path) => path.toLowerCase().endsWith('.jpg'))
            .length;
        await waitForTerminal(
          tester,
          () => jpegSaveCount() == 2,
          tenthsOfSecond: 100,
        );
        final jpegSizes = <int>[
          for (var i = 0; i < destination.savedPaths.length; i++)
            if (destination.savedPaths[i].toLowerCase().endsWith('.jpg'))
              destination.savedSizes[i],
        ];
        expect(jpegSizes, [oldSize, newSize]);
        expect(exportService.batches.map((batch) => batch.itemIds), [
          [first.id],
          [second.id],
          [second.id],
        ]);
        await waitForGalleryCleanup(tester, '${temp.path}/out');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !masterMotion.existsSync(),
  );

  testWidgets(
    'Live Photo remake pauses previous gallery save until cancel or completion',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-live-redo-gallery-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'apple',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
        'livePhotoBundle': false,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await appleStill.copy('${inputDir.path}/live.heic');
          await appleMovie.copy('${inputDir.path}/live.mov');
        });
        Directory('${temp.path}/out').createSync(recursive: true);
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/live.heic',
          '${inputDir.path}/live.mov',
        ], 1);
        final state = homeState(tester);
        final item = state.queueItems.single;
        expect(item.hasAppleLivePair, isTrue);
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(hasLivePhotoOutput(item), isTrue);
        final oldPaths = currentOutputFilePaths(item);
        expect(oldPaths, hasLength(2));
        final oldSizes = [for (final path in oldPaths) File(path).lengthSync()];

        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitForTerminal(
          tester,
          () => item.status == QueueItemStatus.running,
        );
        expect(item.hasRedoResult, isTrue);
        expect(canUseOutputResult(item), isTrue);
        expect(canSaveOutputToGallery(item), isFalse);

        Future<void> savePair() async {
          // The destination records both files before snapshot cleanup finishes.
          var finished = false;
          unawaited(state.saveOutputForItem(item).then((_) => finished = true));
          await waitForTerminal(tester, () => finished, tenthsOfSecond: 100);
          expect(destination.savedPaths, hasLength(2));
        }

        Future<void> openLiveResult() async {
          await openDetails(tester, 'live.heic');
          await tester.scrollUntilVisible(
            find.text('更多'),
            250,
            scrollable: find
                .descendant(
                  of: find.byType(PhotoDetailsSession),
                  matching: find.byType(Scrollable),
                )
                .last,
          );
        }

        await openLiveResult();
        expect(find.text('上次成品'), findsOneWidget);
        expect(find.text('保存'), findsNothing);
        await tester.ensureVisible(find.text('更多'));
        await tester.pump();
        await tester.tap(find.text('更多').hitTestable());
        await pumpRoute(tester);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('保存 HEIF + MOV'), findsNothing);
        expect(find.text('保存到相册'), findsNothing);
        await tester.tapAt(const Offset(8, 8));
        await pumpRoute(tester);
        await closeDetails(tester);

        unawaited(state.saveOutputForItem(item));
        state.showOutputActionsForItem(item);
        await pumpRoute(tester);
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('保存 HEIF + MOV'), findsNothing);
        expect(find.text('保存到相册'), findsNothing);
        await tester.tapAt(const Offset(8, 8));
        await pumpRoute(tester);
        await pumpReal(tester);
        expect(
          exportService.singles,
          isEmpty,
          reason: 'a running remake must not start a gallery snapshot read',
        );
        expect(destination.savedPaths, isEmpty);
        expect(galleryScratchDirs('${temp.path}/out'), isEmpty);

        var cancellable = false;
        for (var i = 0; i < 50; i++) {
          await pumpReal(tester, const Duration(milliseconds: 10));
          if (state.canCancelSingleItemRound(item.id)) {
            cancellable = true;
            break;
          }
        }
        expect(cancellable, isTrue);
        state.cancelSingleItemRound(item.id);
        await waitRoundDone(tester, state);
        expect(item.status, QueueItemStatus.cancelled);
        expect(item.hasRedoResult, isTrue);
        expect(canSaveOutputToGallery(item), isTrue);
        await openLiveResult();
        expect(find.text('保存'), findsOneWidget);
        await closeDetails(tester);
        expect([
          for (final path in currentOutputFilePaths(item))
            File(path).lengthSync(),
        ], oldSizes);

        await savePair();
        expect(exportService.singles, hasLength(1));
        expect(destination.savedSizes, oldSizes);

        destination.savedPaths.clear();
        destination.savedSizes.clear();
        exportService.singles.clear();
        unawaited(state.reconvertQueueItem(item.id));
        expect(await waitForDialog(tester), isTrue);
        await confirmDialog(tester);
        await waitRoundDone(tester, state);
        expect(
          item.status,
          QueueItemStatus.converted,
          reason: item.errorMessage,
        );
        expect(item.hasRedoResult, isFalse);
        expect(canSaveOutputToGallery(item), isTrue);
        final newPaths = currentOutputFilePaths(item);
        final newSizes = [for (final path in newPaths) File(path).lengthSync()];

        await openLiveResult();
        expect(find.text('保存'), findsOneWidget);
        await tester.ensureVisible(find.text('更多'));
        await tester.pump();
        await tester.tap(find.text('更多').hitTestable());
        await tester.pumpAndSettle();
        expect(find.text('保存 HEIF + MOV'), findsOneWidget);
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();
        await closeDetails(tester);

        await savePair();
        expect(destination.savedSizes, newSizes);
        expect(galleryScratchDirs('${temp.path}/out'), isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !appleStill.existsSync() || !appleMovie.existsSync(),
  );

  testWidgets(
    'batch gallery save releases the first snapshot after that item imports',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-gallery-batch-release-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'skipExisting': false,
        'maxConcurrentJobs': 1,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final secondImport = Completer<void>();
      destination.firstVideoWrite = null;
      var imageWrites = 0;
      destination.onImageWrite = () async {
        imageWrites += 1;
        if (imageWrites == 2) await secondImport.future;
      };
      addTearDown(() {
        if (!secondImport.isCompleted) secondImport.complete();
      });
      try {
        final inputDir = Directory('${temp.path}/in')
          ..createSync(recursive: true);
        await tester.runAsync(() async {
          await oppoStill.copy('${inputDir.path}/first.heic');
          await oppoStill.copy('${inputDir.path}/second.heic');
        });
        Directory('${temp.path}/out').createSync(recursive: true);
        await pumpApp(
          tester,
          temp,
          outputExportService: exportService,
          mobileGalleryPlatformOverride: true,
        );
        await dropFiles(tester, [
          '${inputDir.path}/first.heic',
          '${inputDir.path}/second.heic',
        ], 2);
        final state = homeState(tester);
        state.conversionConfig.autoSaveToGallery = true;
        final first = state.queueItems.firstWhere(
          (item) => item.fileName == 'first.heic',
        );
        final second = state.queueItems.firstWhere(
          (item) => item.fileName == 'second.heic',
        );

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state, itemId: second.id);
        expect(
          first.status,
          QueueItemStatus.converted,
          reason: first.errorMessage,
        );
        expect(
          second.status,
          QueueItemStatus.converted,
          reason: second.errorMessage,
        );
        await waitForTerminal(
          tester,
          () => imageWrites >= 2,
          tenthsOfSecond: 100,
        );

        final firstName = File(first.outputPath).uri.pathSegments.last;
        final secondName = File(second.outputPath).uri.pathSegments.last;
        final scratches = galleryScratchDirs('${temp.path}/out');
        final retainedFirst = scratches.any(
          (dir) => dir.listSync().any(
            (entity) => entity.uri.pathSegments.last == firstName,
          ),
        );
        final retainedSecond = scratches.any(
          (dir) => dir.listSync().any(
            (entity) => entity.uri.pathSegments.last == secondName,
          ),
        );
        // Record whether the first snapshot is still held after that import.
        expect(
          retainedFirst,
          isFalse,
          reason:
              'the first snapshot must be released after its gallery import, '
              'not kept until the whole batch finishes',
        );
        expect(retainedSecond, isTrue);
        expect(exportService.batches.map((batch) => batch.itemIds), [
          [first.id],
          [second.id],
        ]);
        expect(destination.savedPaths, [first.outputPath]);

        secondImport.complete();
        await waitForTerminal(
          tester,
          () => destination.savedPaths.length >= 2,
          tenthsOfSecond: 100,
        );
        expect(exportService.batches.map((batch) => batch.itemIds), [
          [first.id],
          [second.id],
        ]);
        expect(destination.savedPaths, [first.outputPath, second.outputPath]);
        await waitForGalleryCleanup(tester, '${temp.path}/out');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
    skip: !oppoStill.existsSync(),
  );

  Future<void> restoreConvertedQueue(
    WidgetTester tester,
    Directory temp,
    List<QueueItem> items, {
    OutputExportService? outputExportService,
  }) async {
    final checkpoint = Checkpoint(
      header: CheckpointHeader(
        configHash: '',
        totalJobs: items.length,
        startedAt: DateTime.now(),
        appVersion: '0.4.8',
      ),
      items: CheckpointService.createItemsFromQueue(items),
    );
    File(
      '${temp.path}/xdremux_checkpoint.jsonl',
    ).writeAsStringSync(checkpoint.toJsonl());
    await pumpApp(
      tester,
      temp,
      outputExportService: outputExportService,
      mobileGalleryPlatformOverride: true,
    );
    for (var i = 0; i < 80 && !tester.any(find.text('恢复')); i++) {
      await pumpReal(tester);
    }
    await tester.tap(find.text('恢复'));
    await tester.pump();
    await waitForTerminal(
      tester,
      () => homeState(tester).queueItems.length == items.length,
    );
  }

  testWidgets(
    'running remake refuses gallery save until the previous still is idle again',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-running-gallery-save-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'skipExisting': false,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      try {
        final input = File('${temp.path}/in/photo.heic')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(const [1, 2, 3, 4]);
        final output = File('${temp.path}/out/photo.heic')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(const [9, 8, 7, 6]);
        final item = QueueItem(
          id: 'photo',
          inputPath: input.path,
          outputPath: output.path,
          status: QueueItemStatus.converted,
          publishedOutputPaths: [output.path],
        );
        final pendingInput = File('${temp.path}/in/pending.heic')
          ..writeAsBytesSync(const [5, 5, 5]);
        final pending = QueueItem(
          id: 'pending',
          inputPath: pendingInput.path,
          outputPath: '${temp.path}/out/pending.heic',
        );
        await restoreConvertedQueue(tester, temp, [
          item,
          pending,
        ], outputExportService: exportService);
        final state = homeState(tester);
        final restored = state.queueItems.firstWhere(
          (entry) => entry.fileName == 'photo.heic',
        );
        expect(restored.status, QueueItemStatus.converted);
        restored.captureSuccessfulResultForRedo();
        restored.redoPending = true;
        restored.status = QueueItemStatus.running;
        expect(canSaveOutputToGallery(restored), isFalse);

        unawaited(state.saveOutputForItem(restored));
        state.showOutputActionsForItem(restored);
        await tester.pumpAndSettle();
        expect(find.text('保存到相册'), findsNothing);
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();
        await pumpReal(tester);
        expect(exportService.singles, isEmpty);
        expect(destination.savedPaths, isEmpty);
        expect(galleryScratchDirs(temp.path), isEmpty);

        restored.status = QueueItemStatus.cancelled;
        expect(canSaveOutputToGallery(restored), isTrue);
        unawaited(state.saveOutputForItem(restored));
        await waitForTerminal(
          tester,
          () => destination.savedPaths.isNotEmpty,
          tenthsOfSecond: 100,
        );
        expect(destination.savedPaths, [output.path]);
        expect(exportService.singles, hasLength(1));
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
  );

  testWidgets(
    'save-all releases the first still snapshot after that import finishes',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-save-all-release-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'skipExisting': false,
      });
      final destination = RecordingGalleryDestination();
      final exportService = RecordingOutputExportService(destination);
      final secondImport = Completer<void>();
      var imageWrites = 0;
      destination.onImageWrite = () async {
        imageWrites += 1;
        if (imageWrites == 2) await secondImport.future;
      };
      addTearDown(() {
        if (!secondImport.isCompleted) secondImport.complete();
      });
      try {
        Directory('${temp.path}/out').createSync(recursive: true);
        Directory('${temp.path}/in').createSync(recursive: true);
        final items = <QueueItem>[];
        for (final name in ['first', 'second']) {
          final input = File('${temp.path}/in/$name.heic')
            ..writeAsBytesSync([1, 2, 3, name.length]);
          final output = File('${temp.path}/out/${name}_iso.heic')
            ..writeAsBytesSync([9, 8, 7, name.length]);
          items.add(
            QueueItem(
              id: name,
              inputPath: input.path,
              outputPath: output.path,
              status: QueueItemStatus.converted,
              publishedOutputPaths: [output.path],
            ),
          );
        }
        final pendingInput = File('${temp.path}/in/pending.heic')
          ..writeAsBytesSync(const [4, 4, 4]);
        items.add(
          QueueItem(
            id: 'pending',
            inputPath: pendingInput.path,
            outputPath: '${temp.path}/out/pending.heic',
          ),
        );
        await restoreConvertedQueue(
          tester,
          temp,
          items,
          outputExportService: exportService,
        );
        final state = homeState(tester);
        expect(
          state.queueItems
              .where((item) => item.status == QueueItemStatus.converted)
              .length,
          2,
        );

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(400, 800);
        addTearDown(tester.view.reset);
        await tester.pump();
        final primary = find.byKey(const Key('batch-primary'));
        expect(
          find.descendant(of: primary, matching: find.text('全部转换（1）')),
          findsOneWidget,
        );
        final saveAll = find.byTooltip('全部保存到相册');
        expect(saveAll.hitTestable(), findsOneWidget);
        await tester.tap(saveAll);
        await waitForTerminal(
          tester,
          () => imageWrites >= 2,
          tenthsOfSecond: 100,
        );

        expect(
          tester
              .widget<IconButton>(
                find.ancestor(of: saveAll, matching: find.byType(IconButton)),
              )
              .onPressed,
          isNull,
        );
        final firstName = 'first_iso.heic';
        final secondName = 'second_iso.heic';
        final scratches = galleryScratchDirs('${temp.path}/out');
        final retainedFirst = scratches.any(
          (dir) => dir.listSync().any(
            (entity) => entity.uri.pathSegments.last == firstName,
          ),
        );
        final retainedSecond = scratches.any(
          (dir) => dir.listSync().any(
            (entity) => entity.uri.pathSegments.last == secondName,
          ),
        );
        expect(
          retainedFirst,
          isFalse,
          reason:
              'the first snapshot must be released after its gallery import, '
              'not kept until the whole batch finishes',
        );
        expect(retainedSecond, isTrue);

        secondImport.complete();
        await waitForTerminal(
          tester,
          () => destination.savedPaths.length >= 2,
          tenthsOfSecond: 100,
        );
        expect(destination.savedPaths, [
          items[0].outputPath,
          items[1].outputPath,
        ]);
        await waitForGalleryCleanup(tester, '${temp.path}/out');

        state.removeQueueItem(
          state.queueItems
              .singleWhere((item) => item.status == QueueItemStatus.pending)
              .id,
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(of: primary, matching: find.text('全部保存到相册')),
          findsOneWidget,
        );
        expect(tester.widget<ColorOsButton>(primary).onPressed, isNotNull);
        expect(saveAll, findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () =>
              temp.existsSync() ? temp.delete(recursive: true) : Future.value(),
        );
      }
    },
  );
}
