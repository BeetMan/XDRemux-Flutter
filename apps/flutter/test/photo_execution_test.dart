import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_execution.dart';

ConversionConfig testConfig(Directory outputDir) {
  final config = ConversionConfig(outputDirectory: outputDir.path);
  config.outputTarget = OutputTarget.oppoHeic;
  return config;
}

QueueItem testItem(
  Directory root,
  String name, {
  String? id,
  String extension = 'heic',
  bool appleLive = false,
  bool motion = false,
  MotionPhotoMode motionMode = MotionPhotoMode.still,
}) {
  final input = File('${root.path}${Platform.pathSeparator}$name.$extension')
    ..createSync(recursive: true);
  final movie = appleLive
      ? (File('${root.path}${Platform.pathSeparator}$name.mov')
          ..createSync(recursive: true))
      : null;
  return QueueItem(
    id: id ?? name,
    inputPath: input.path,
    outputPath: input.path,
    appleLiveMoviePath: movie?.path,
    motionPhoto: motion
        ? const MotionPhotoSummary(
            kind: 'androidMotionPhotoV1',
            stillBytes: 100,
            videoBytes: 200,
            streamCount: 1,
          )
        : null,
    motionPhotoMode: motionMode,
    motionPhotoModeOverride: motion ? motionMode : null,
  );
}

void main() {
  late Directory temp;
  late Directory inputDir;
  late Directory outputDir;
  late ConversionConfig config;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('xdremux-photo-execution-');
    inputDir = Directory('${temp.path}${Platform.pathSeparator}in')
      ..createSync();
    outputDir = Directory('${temp.path}${Platform.pathSeparator}out')
      ..createSync();
    config = testConfig(outputDir);
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  PhotoQueuePlanSnapshot snapshot(List<QueueItem> queue) =>
      buildPhotoQueuePlanSnapshot(queue, config, fallbackDir: outputDir.path);

  group('output artifact inventory', () {
    test('same output names conflict on both plans', () {
      final a = testItem(inputDir, 'same', id: 'a');
      final b = testItem(inputDir, 'same', id: 'b', extension: 'heif');

      final result = snapshot([a, b]);

      expect(result.byItemId['a']!.executable, isFalse);
      expect(result.byItemId['b']!.executable, isFalse);
      expect(
        result.byItemId['a']!.blockers.any(
          (block) => block.kind == PhotoPlanBlockKind.duplicateOutput,
        ),
        isTrue,
      );
      expect(
        result.byItemId['b']!.blockers.any(
          (block) => block.kind == PhotoPlanBlockKind.duplicateOutput,
        ),
        isTrue,
      );
    });

    test('Live Photo artifact comparison detects a MOV-only collision', () {
      final left = PhotoOutputArtifact(
        '${outputDir.path}${Platform.pathSeparator}left.mov',
        PhotoOutputArtifactRole.liveMovie,
      );
      final right = PhotoOutputArtifact(
        '${outputDir.path}${Platform.pathSeparator}left.mov',
        PhotoOutputArtifactRole.liveMovie,
      );
      final unrelated = PhotoOutputArtifact(
        '${outputDir.path}${Platform.pathSeparator}right.mov',
        PhotoOutputArtifactRole.liveMovie,
      );

      expect(artifactPathsOverlap(left, right), isTrue);
      expect(artifactPathsOverlap(left, unrelated), isFalse);
    });

    test('a .pvt package occupies the package root and its members', () {
      final bundled = testItem(
        inputDir,
        'live',
        id: 'bundled',
        appleLive: true,
      );
      bundled.overrideAppleLivePhotoMode(AppleLivePhotoMode.appleLivePhoto);
      config.livePhotoBundle = true;
      final plan = buildPhotoItemPlan(
        bundled,
        config,
        fallbackDir: outputDir.path,
      );
      final flat = plan.outputPath;
      final bundledStill = livePhotoBundledPath(flat);
      final bundle = livePhotoBundleDir(bundledStill)!;

      expect(
        plan.artifacts.map((artifact) => artifact.path),
        containsAll(<String>[
          bundle,
          bundledStill,
          livePhotoMoviePath(bundledStill),
          '$bundle${Platform.pathSeparator}metadata.plist',
        ]),
      );
      expect(
        plan.artifacts
            .firstWhere((artifact) => artifact.path == bundle)
            .isDirectory,
        isTrue,
      );
    });

    test(
      'split Motion Photo inventory includes motion and primary streams',
      () {
        final item = testItem(
          inputDir,
          'motion',
          motion: true,
          motionMode: MotionPhotoMode.stillAndVideo,
        );
        item.motionPhoto = const MotionPhotoSummary(
          kind: 'oppoDualStream',
          stillBytes: 100,
          videoBytes: 200,
          streamCount: 2,
          hasSeparatePrimaryVideo: true,
        );

        final plan = buildPhotoItemPlan(
          item,
          config,
          fallbackDir: outputDir.path,
        );
        final stem = File(
          plan.outputPath,
        ).uri.pathSegments.last.replaceAll(RegExp(r'\.[^.]+$'), '');
        final parent = File(plan.outputPath).parent.path;

        expect(
          plan.artifacts.map((artifact) => artifact.path),
          containsAll(<String>[
            plan.outputPath,
            '$parent${Platform.pathSeparator}$stem.motion.mp4',
            '$parent${Platform.pathSeparator}$stem.primary.mp4',
          ]),
        );
      },
    );
  });

  group('existing artifact completeness', () {
    test('an incomplete Apple pair is not treated as a skippable output', () {
      final item = testItem(inputDir, 'live', appleLive: true);
      item.overrideAppleLivePhotoMode(AppleLivePhotoMode.appleLivePhoto);
      config.skipExisting = true;
      config.livePhotoBundle = false;
      final initial = buildPhotoItemPlan(
        item,
        config,
        fallbackDir: outputDir.path,
      );
      File(initial.outputPath).writeAsBytesSync(const [1]);

      final plan = buildPhotoItemPlan(
        item,
        config,
        fallbackDir: outputDir.path,
      );

      expect(plan.outputExists, isTrue);
      expect(plan.anyArtifactExists, isTrue);
      expect(plan.allArtifactsExist, isFalse);
      expect(plan.skipsExisting, isFalse);
      expect(plan.willOverwriteExisting, isTrue);
    });

    test('a complete Apple pair is skipped only while skip-existing is on', () {
      final item = testItem(inputDir, 'live', appleLive: true);
      item.overrideAppleLivePhotoMode(AppleLivePhotoMode.appleLivePhoto);
      config.skipExisting = true;
      config.livePhotoBundle = false;
      final initial = buildPhotoItemPlan(
        item,
        config,
        fallbackDir: outputDir.path,
      );
      File(initial.outputPath).writeAsBytesSync(const [1]);
      File(livePhotoMoviePath(initial.outputPath)).writeAsBytesSync(const [2]);

      final plan = buildPhotoItemPlan(
        item,
        config,
        fallbackDir: outputDir.path,
      );
      expect(plan.allArtifactsExist, isTrue);
      expect(plan.skipsExisting, isTrue);
      expect(plan.willOverwriteExisting, isFalse);

      final forced = buildPhotoItemPlan(
        item,
        config,
        fallbackDir: outputDir.path,
        forceRerun: true,
      );
      expect(forced.skipsExisting, isFalse);
      expect(forced.willOverwriteExisting, isTrue);
    });
  });

  group('published output facts', () {
    test(
      'a completed Google Motion Photo is a single file without a MOV artifact',
      () {
        final item = testItem(inputDir, 'live', appleLive: true);
        item.status = QueueItemStatus.converted;
        item.outputPath =
            '${outputDir.path}${Platform.pathSeparator}live_MP.jpg';
        item.appleLivePhotoMode = AppleLivePhotoMode.googleJpeg;
        item.completedAppleLivePhotoMode = AppleLivePhotoMode.googleJpeg;

        final artifacts = publishedPhotoOutputArtifactsFor(item);

        expect(artifacts.single.path, item.outputPath);
        expect(
          artifacts.any((artifact) => artifact.path.endsWith('.mov')),
          isFalse,
        );
      },
    );

    test('a completed Apple Live Photo keeps its MOV artifact', () {
      final item = testItem(inputDir, 'live', appleLive: true);
      item.status = QueueItemStatus.converted;
      item.outputPath =
          '${outputDir.path}${Platform.pathSeparator}live_iso.heic';
      item.appleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
      item.completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;

      final paths = publishedPhotoOutputArtifactsFor(
        item,
      ).map((artifact) => artifact.path).toList();

      expect(paths, contains(item.outputPath));
      expect(paths, contains(livePhotoMoviePath(item.outputPath)));
    });
  });

  group('queue cross-checks', () {
    test('an output cannot overwrite another item input', () {
      final first = testItem(inputDir, 'first', id: 'first');
      final second = testItem(outputDir, 'first_iso', id: 'second');

      final result = snapshot([first, second]);
      final firstPlan = result.byItemId['first']!;
      final secondPlan = result.byItemId['second']!;

      expect(
        firstPlan.blockers.any(
          (block) => block.kind == PhotoPlanBlockKind.protectedInput,
        ),
        isTrue,
      );
      expect(
        secondPlan.blockers.any(
          (block) => block.kind == PhotoPlanBlockKind.protectedInput,
        ),
        isFalse,
      );
    });

    test('an output cannot overwrite another item published result', () {
      final first = testItem(inputDir, 'first', id: 'first');
      final completed = testItem(inputDir, 'completed', id: 'completed');
      final published = File(
        '${outputDir.path}${Platform.pathSeparator}first_iso.heic',
      )..writeAsBytesSync(const [1]);
      completed.status = QueueItemStatus.converted;
      completed.outputPath = published.path;
      completed.publishedOutputPaths.add(published.path);

      final result = snapshot([first, completed]);

      expect(
        result.byItemId['first']!.blockers.any(
          (block) => block.kind == PhotoPlanBlockKind.protectedOutput,
        ),
        isTrue,
      );
    });

    test(
      'a pending offender does not make the completed owner unexecutable',
      () {
        final pending = testItem(inputDir, 'first', id: 'pending');
        final completed = testItem(inputDir, 'completed', id: 'completed');
        final published = File(
          '${outputDir.path}${Platform.pathSeparator}first_iso.heic',
        )..writeAsBytesSync(const [1]);
        completed.status = QueueItemStatus.converted;
        completed.outputPath = published.path;
        completed.publishedOutputPaths.add(published.path);

        final result = snapshot([pending, completed]);

        expect(result.byItemId['pending']!.executable, isFalse);
        expect(result.byItemId['completed']!.executable, isTrue);
      },
    );

    test(
      'an admission-blocked plan does not poison an independent valid plan',
      () {
        final valid = testItem(inputDir, 'same', id: 'valid');
        final invalid = testItem(
          inputDir,
          'same',
          id: 'invalid',
          extension: 'heif',
        );
        invalid.admissionIssue = const PhotoAdmissionIssue(
          PhotoAdmissionIssueKind.requestUnsupported,
          'styles are unavailable',
        );

        final result = snapshot([valid, invalid]);

        expect(result.byItemId['valid']!.executable, isTrue);
        expect(result.byItemId['invalid']!.executable, isFalse);
        expect(
          result.byItemId['invalid']!.blockers.single.kind,
          PhotoPlanBlockKind.admissionBlocked,
        );
      },
    );

    test('changing a target clears a resolved output conflict on rebuild', () {
      final a = testItem(inputDir, 'same', id: 'a');
      final b = testItem(inputDir, 'same', id: 'b', extension: 'heif');
      expect(snapshot([a, b]).byItemId['a']!.executable, isFalse);

      b.photoOptions = const PhotoOptions(outputTarget: OutputTarget.hdrJpeg);
      final rebuilt = snapshot([a, b]);

      expect(rebuilt.byItemId['a']!.executable, isTrue);
      expect(rebuilt.byItemId['b']!.executable, isTrue);
    });
  });

  group('round selection', () {
    test('batch selects IDs in queue order without mutating failed items', () {
      final a = testItem(inputDir, 'a');
      final b = testItem(inputDir, 'b')..status = QueueItemStatus.failed;
      final c = testItem(inputDir, 'c')..status = QueueItemStatus.converted;
      final result = snapshot([a, b, c]);

      final tasks = selectBatchTasks([a, b, c], result);

      expect(tasks.map((task) => task.itemId), ['a', 'b']);
      expect(b.status, QueueItemStatus.failed);
    });

    test(
      'batch explicit redo IDs opt in successful items without mutation',
      () {
        final done = testItem(inputDir, 'done')
          ..status = QueueItemStatus.converted;
        final pending = testItem(inputDir, 'pending');
        final result = snapshot([done, pending]);

        expect(
          selectBatchTasks([done, pending], result).map((task) => task.itemId),
          ['pending'],
        );

        final redoSnapshot = buildPhotoQueuePlanSnapshot(
          [done, pending],
          config,
          fallbackDir: outputDir.path,
          forceRerunIds: {'done'},
        );
        final tasks = selectBatchTasks(
          [done, pending],
          redoSnapshot,
          explicitRerunIds: {'done'},
        );
        expect(tasks.map((task) => task.itemId), ['done', 'pending']);
        expect(tasks.first.forceRerun, isTrue);
        expect(done.status, QueueItemStatus.converted);
        expect(done.redoPending, isFalse);
      },
    );

    test('single selection requires explicit redo for a completed item', () {
      final item = testItem(inputDir, 'done')
        ..status = QueueItemStatus.converted;
      final result = snapshot([item]);

      expect(selectSingleTask(item, result), isNull);
      final redoSnapshot = buildPhotoQueuePlanSnapshot(
        [item],
        config,
        fallbackDir: outputDir.path,
        forceRerunIds: {item.id},
      );
      expect(
        selectSingleTask(item, redoSnapshot, explicitRerun: true)?.itemId,
        item.id,
      );
    });

    test('schedule completes out of order and reports not-started IDs', () {
      final schedule = PhotoExecutionSchedule(['a', 'b', 'c']);

      expect(schedule.dispatch(2), ['a', 'b']);
      schedule.complete('b');
      expect(schedule.running, {'a'});
      expect(schedule.notStarted, ['c']);
      expect(schedule.dispatch(1), ['c']);
      schedule.complete('a');
      schedule.complete('c');
      expect(schedule.exhausted, isTrue);
    });

    test(
      'schedule cancellation keeps running IDs and drops only not-started IDs',
      () {
        final schedule = PhotoExecutionSchedule(['a', 'b', 'c', 'd']);

        expect(schedule.dispatch(2), ['a', 'b']);
        expect(schedule.cancelNotStarted(), ['c', 'd']);
        expect(schedule.running, {'a', 'b'});
        expect(schedule.dispatch(2), isEmpty);
        schedule.complete('a');
        expect(schedule.exhausted, isFalse);
        schedule.complete('b');
        expect(schedule.exhausted, isTrue);
      },
    );

    test(
      'confirmed task config is frozen when global defaults later change',
      () {
        config.jpegQuality = 95;
        final item = testItem(inputDir, 'frozen');
        final result = snapshot([item]);
        final task = selectSingleTask(item, result)!;

        config.outputTarget = OutputTarget.hdrJpeg;
        config.jpegQuality = 80;
        config.fileNameSuffix = '_later';

        expect(task.config.outputTarget, OutputTarget.oppoHeic);
        expect(task.config.jpegQuality, 95);
        expect(task.outputPath, endsWith('frozen_iso.heic'));
      },
    );

    test(
      'round outcomes and auto-save selection are scoped to selected IDs',
      () {
        final selected = testItem(inputDir, 'selected', id: 'selected');
        final other = testItem(inputDir, 'other', id: 'other')
          ..status = QueueItemStatus.converted;
        final skipped = testItem(inputDir, 'skipped', id: 'skipped');
        final failed = testItem(inputDir, 'failed', id: 'failed');
        final cancelled = testItem(inputDir, 'cancelled', id: 'cancelled');
        final result = snapshot([selected, skipped, failed, cancelled]);
        final round = PhotoExecutionRound(
          tasks: selectBatchTasks([
            selected,
            skipped,
            failed,
            cancelled,
          ], result),
          batch: false,
        );

        round.recordOutcome(selected.id, QueueItemStatus.converted);
        round.recordOutcome(skipped.id, QueueItemStatus.skippedExisting);
        round.recordOutcome(failed.id, QueueItemStatus.failed);
        round.recordOutcome(cancelled.id, QueueItemStatus.cancelled);
        round.recordOutcome(other.id, QueueItemStatus.failed);
        selected.status = QueueItemStatus.converted;
        skipped.status = QueueItemStatus.skippedExisting;
        failed.status = QueueItemStatus.failed;
        cancelled.status = QueueItemStatus.cancelled;

        expect(round.stats.total, 4);
        expect(round.stats.converted, 1);
        expect(round.stats.skippedExisting, 1);
        expect(round.stats.failed, 1);
        expect(round.stats.cancelled, 1);
        expect(
          newlyConvertedItemsForRound([
            selected,
            other,
            skipped,
            failed,
            cancelled,
          ], round).map((item) => item.id),
          ['selected'],
        );
      },
    );
  });
}
