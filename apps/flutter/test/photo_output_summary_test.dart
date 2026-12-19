import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/widgets/photo_output_summary.dart';

void main() {
  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('xdremux-output-summary-');
  });
  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  QueueItem item({
    bool applePair = false,
    bool embeddedMotion = false,
    int streamCount = 1,
    bool separatePrimaryVideo = false,
  }) {
    final input = File('${temp.path}/photo.heic')..writeAsBytesSync(const [1]);
    return QueueItem(
      id: 'photo',
      inputPath: input.path,
      outputPath: '${temp.path}/out/photo.heic',
      appleLiveMoviePath: applePair ? '${temp.path}/photo.mov' : null,
      motionPhoto: embeddedMotion
          ? MotionPhotoSummary(
              kind: 'androidMotionPhotoV1',
              stillBytes: 100,
              videoBytes: 200,
              streamCount: streamCount,
              hasSeparatePrimaryVideo: separatePrimaryVideo,
            )
          : null,
    );
  }

  ConversionConfig config(OutputTarget target) {
    final result = ConversionConfig(
      outputDirectory: '${temp.path}/out',
      jpegQuality: 90,
    );
    result.outputTarget = target;
    return result;
  }

  PhotoItemPlan planFor(QueueItem queueItem, ConversionConfig global) =>
      buildPhotoQueuePlanSnapshot(
        [queueItem],
        global,
        fallbackDir: '${temp.path}/out',
      ).byItemId[queueItem.id]!;

  test(
    'Apple Live Photo composition, bundle detail and artifacts are explicit',
    () {
      final queueItem = item(applePair: true);
      final global = config(OutputTarget.appleHeic)..livePhotoBundle = true;
      final description = describePhotoOutput(
        queueItem,
        planFor(queueItem, global),
      );

      expect(description.summary, contains('Apple 实况（HEIC + MOV）'));
      expect(description.detail, contains('.pvt 实况照片包'));
      expect(
        description.artifactPaths.any(
          (path) => path.endsWith('metadata.plist'),
        ),
        isTrue,
      );
      expect(
        description.artifactPaths.any((path) => path.endsWith('.mov')),
        isTrue,
      );
      expect(description.artifactPaths, contains(description.fullPath));
      expect(description.fullPath, contains('.pvt${Platform.pathSeparator}'));
      expect(
        description.artifactPaths.any(
          (path) => path.toLowerCase().endsWith('.pvt'),
        ),
        isTrue,
      );
    },
  );

  test('Google JPEG is described as one embedded file with quality', () {
    final queueItem = item(applePair: true)
      ..overrideAppleLivePhotoMode(AppleLivePhotoMode.googleJpeg);
    final global = config(OutputTarget.oppoHeic);
    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, global),
    );

    expect(description.summary, contains('Google 动态照片 JPEG'));
    expect(description.summary, contains('质量 90'));
    expect(description.detail, contains('单文件'));
    expect(description.artifactPaths, hasLength(1));
    expect(description.artifactPaths.single, endsWith('_MP.jpg'));
  });

  test('split Motion Photo lists the still and every planned video', () {
    final queueItem = item(
      embeddedMotion: true,
      streamCount: 2,
      separatePrimaryVideo: true,
    )..overrideMotionPhotoMode(MotionPhotoMode.stillAndVideo);
    final global = config(OutputTarget.oppoHeic);
    final plan = planFor(queueItem, global);
    final description = describePhotoOutput(queueItem, plan);

    expect(description.summary, contains('HEIC + 视频（MP4）'));
    expect(description.detail, contains('2 个拆分视频'));
    expect(
      description.artifactPaths.where((path) => path.endsWith('.mp4')),
      hasLength(2),
    );
  });

  test('JPEG degradation keeps the compose edit value visible', () {
    final queueItem = item(embeddedMotion: true)
      ..overrideMotionPhotoMode(MotionPhotoMode.livePhotoPair);
    final global = config(OutputTarget.oppoHeic);
    queueItem.updatePhotoOptions(
      global,
      (options) => options.copyWith(outputTarget: OutputTarget.hdrJpeg),
    );
    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, global),
    );

    expect(description.summary, contains('ISO HDR JPEG'));
    expect(description.editOverride, contains('编辑选择：合成 Apple 实况'));
    expect(description.editOverride, contains('按仅静帧执行'));
  });

  test(
    'actual result keeps completed quality and container after later edits',
    () {
      final queueItem = item(embeddedMotion: true)
        ..status = QueueItemStatus.converted;
      final global = config(OutputTarget.oppoHeic);
      queueItem.updatePhotoOptions(
        global,
        (options) => options.copyWith(
          outputTarget: OutputTarget.hdrJpeg,
          jpegQuality: 90,
        ),
      );
      final completedPlan = planFor(queueItem, global);
      queueItem
        ..completedTarget = OutputTarget.hdrJpeg
        ..completedMotionPhotoMode = MotionPhotoMode.still
        ..completedPhotoOptions = PhotoOptions.fromConfig(
          completedPlan.effectiveConfig,
        ).copyWith(outputTarget: OutputTarget.hdrJpeg)
        ..publishedOutputPaths.add('${temp.path}/out/photo.jpg');

      queueItem.updatePhotoOptions(
        global,
        (options) => options.copyWith(
          outputTarget: OutputTarget.appleHeic,
          jpegQuality: 80,
        ),
      );
      final description = describePhotoOutput(
        queueItem,
        planFor(queueItem, global),
        actualResult: true,
      );

      expect(description.summary, contains('ISO HDR JPEG'));
      expect(description.summary, contains('质量 90'));
      expect(description.summary, isNot(contains('质量 80')));
      expect(description.detail, contains('单个 ISO HDR JPEG'));
    },
  );

  test('policy skip actions and wording use the original input', () {
    final queueItem = item(embeddedMotion: true)
      ..status = QueueItemStatus.skippedPolicy
      ..outputPath = '';
    final global = config(OutputTarget.oppoHeic);
    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, global),
      actualResult: true,
    );

    expect(description.summary, '使用原图');
    expect(description.fullPath, queueItem.inputPath);
    expect(description.artifactPaths, [queueItem.inputPath]);
    expect(description.detail, contains('按策略不转换'));
  });

  test('actual Google JPEG result lists only the current generated file', () {
    final queueItem = item(applePair: true)
      ..status = QueueItemStatus.converted
      ..outputPath = '${temp.path}/out/photo_MP.jpg'
      ..completedAppleLivePhotoMode = AppleLivePhotoMode.googleJpeg
      ..completedTarget = OutputTarget.hdrJpeg;
    queueItem.publishedOutputPaths.addAll([
      '${temp.path}/out/photo_iso.heic',
      '${temp.path}/out/photo_iso.mov',
      queueItem.outputPath,
    ]);

    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, config(OutputTarget.hdrJpeg)),
      actualResult: true,
    );

    expect(description.detail, contains('单文件'));
    expect(description.artifactPaths, currentOutputFilePaths(queueItem));
    expect(description.artifactPaths, [queueItem.outputPath]);
    expect(
      description.artifactPaths.any((path) => path.endsWith('photo_iso.mov')),
      isFalse,
    );
  });

  test(
    'split motion redone as a still drops historical videos from the result',
    () {
      final queueItem =
          item(embeddedMotion: true, streamCount: 2, separatePrimaryVideo: true)
            ..status = QueueItemStatus.converted
            ..outputPath = '${temp.path}/out/photo_iso.heic'
            ..completedTarget = OutputTarget.appleHeic
            ..completedMotionPhotoMode = MotionPhotoMode.still;
      queueItem.publishedOutputPaths.addAll([
        '${temp.path}/out/photo_iso.heic',
        '${temp.path}/out/photo_iso.motion.mp4',
        '${temp.path}/out/photo_iso.primary.mp4',
      ]);

      final description = describePhotoOutput(
        queueItem,
        planFor(queueItem, config(OutputTarget.appleHeic)),
        actualResult: true,
      );

      expect(description.artifactPaths, [queueItem.outputPath]);
      expect(description.detail, contains('单个 HEIC 文件'));
      expect(description.detail, isNot(contains('拆分视频')));
    },
  );

  test('redo-pending split result keeps the captured generation videos', () {
    final queueItem =
        item(embeddedMotion: true, streamCount: 2, separatePrimaryVideo: true)
          ..status = QueueItemStatus.converted
          ..outputPath = '${temp.path}/out/photo_iso.heic'
          ..completedTarget = OutputTarget.appleHeic
          ..completedMotionPhotoMode = MotionPhotoMode.stillAndVideo;
    final splitStill = queueItem.outputPath;
    queueItem.publishedOutputPaths.addAll([
      splitStill,
      '${temp.path}/out/photo_iso.motion.mp4',
      '${temp.path}/out/photo_iso.primary.mp4',
    ]);
    queueItem.markTerminalForRedo();
    queueItem.overrideMotionPhotoMode(MotionPhotoMode.still);
    queueItem.outputPath = '${temp.path}/out/photo_new.jpg';

    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, config(OutputTarget.hdrJpeg)),
      actualResult: true,
    );

    expect(description.fullPath, splitStill);
    expect(description.artifactPaths, currentOutputFilePaths(queueItem));
    expect(
      description.artifactPaths.where((path) => path.endsWith('.mp4')),
      hasLength(2),
    );
    expect(description.detail, contains('2 个拆分视频'));
    expect(description.artifactPaths, isNot(contains(queueItem.outputPath)));
  });

  test('bundled Live Photo redo uses the captured package path', () {
    final bundle = '${temp.path}/out/photo_iso.pvt';
    final bundledStill = '$bundle${Platform.pathSeparator}photo_iso.heic';
    final bundledMovie = '$bundle${Platform.pathSeparator}photo_iso.mov';
    final metadata = '$bundle${Platform.pathSeparator}metadata.plist';
    final queueItem = item(applePair: true)
      ..status = QueueItemStatus.converted
      ..outputPath = bundledStill
      ..completedTarget = OutputTarget.appleHeic
      ..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto
      ..completedPhotoOptions = const PhotoOptions(
        outputTarget: OutputTarget.appleHeic,
      );
    queueItem.publishedOutputPaths.addAll([
      bundle,
      bundledStill,
      bundledMovie,
      metadata,
    ]);
    queueItem.markTerminalForRedo();
    queueItem.overrideAppleLivePhotoMode(AppleLivePhotoMode.googleJpeg);
    queueItem.outputPath = '${temp.path}/out/photo_MP.jpg';

    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, config(OutputTarget.hdrJpeg)),
      actualResult: true,
    );

    expect(description.fullPath, bundledStill);
    expect(description.detail, contains('.pvt 实况照片包'));
    expect(description.artifactPaths, [
      bundle,
      bundledStill,
      bundledMovie,
      metadata,
    ]);
    expect(description.artifactPaths, isNot(contains(queueItem.outputPath)));
  });

  test('checkpoint restart preserves bundled redo provenance and display', () {
    final bundle = '${temp.path}/out/photo_iso.pvt';
    final bundledStill = '$bundle${Platform.pathSeparator}photo_iso.heic';
    final bundledMovie = '$bundle${Platform.pathSeparator}photo_iso.mov';
    final metadata = '$bundle${Platform.pathSeparator}metadata.plist';
    final queueItem = item(applePair: true)
      ..status = QueueItemStatus.converted
      ..outputPath = bundledStill
      ..completedTarget = OutputTarget.appleHeic
      ..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto
      ..completedPhotoOptions = const PhotoOptions(
        outputTarget: OutputTarget.appleHeic,
      );
    queueItem.publishedOutputPaths.addAll([
      bundle,
      bundledStill,
      bundledMovie,
      metadata,
    ]);
    queueItem.markTerminalForRedo();
    queueItem.overrideAppleLivePhotoMode(AppleLivePhotoMode.googleJpeg);
    queueItem.outputPath = '${temp.path}/out/photo_MP.jpg';

    final wire =
        jsonDecode(
              jsonEncode(
                CheckpointService.createItemsFromQueue([
                  queueItem,
                ]).single.toJson(),
              ),
            )
            as Map<String, dynamic>;
    final restored = CheckpointService.queueItemFromCheckpoint(
      CheckpointItem.fromJson(wire),
      config(OutputTarget.hdrJpeg),
      fallbackId: 'restored-photo',
      fallbackDir: '${temp.path}/out',
    );

    expect(restored.redoPending, isTrue);
    expect(restored.redoResultPath, bundledStill);
    expect(restored.outputPath, isNot(bundledStill));
    final description = describePhotoOutput(
      restored,
      planFor(restored, config(OutputTarget.hdrJpeg)),
      actualResult: true,
    );
    expect(description.fullPath, bundledStill);
    expect(description.detail, contains('.pvt 实况照片包'));
    expect(description.artifactPaths, [
      bundle,
      bundledStill,
      bundledMovie,
      metadata,
    ]);
  });

  test(
    'planned 4:4:4 wording is limited to newly encoded non-ISO gain maps',
    () {
      final nonIso = item()..hdrKind = 'apple';
      final global = config(OutputTarget.appleHeic)..gainMap444 = true;
      var description = describePhotoOutput(nonIso, planFor(nonIso, global));
      expect(description.summary, contains('增益图 4:4:4'));

      global.gainMap444 = false;
      description = describePhotoOutput(nonIso, planFor(nonIso, global));
      expect(description.summary, isNot(contains('4:4:4')));

      final iso = item()..hdrKind = 'iso';
      global.gainMap444 = true;
      description = describePhotoOutput(iso, planFor(iso, global));
      expect(description.summary, isNot(contains('4:4:4')));
    },
  );

  test(
    'completed ISO passthrough omits sampling with styles across restart',
    () {
      final queueItem = item()
        ..hdrKind = 'iso'
        ..status = QueueItemStatus.converted
        ..completedTarget = OutputTarget.appleHeic
        ..completedPhotoOptions = const PhotoOptions(
          outputTarget: OutputTarget.appleHeic,
          applePhotographicStyles3: true,
          applePortrait: true,
          gainMap444: true,
        );
      queueItem.publishedOutputPaths.add(queueItem.outputPath);

      for (final enabled in [false, true]) {
        final global = config(OutputTarget.appleHeic)..gainMap444 = enabled;
        final description = describePhotoOutput(
          queueItem,
          planFor(queueItem, global),
          actualResult: true,
        );
        expect(description.summary, contains('摄影风格 3'));
        expect(description.summary, contains('人像'));
        expect(description.summary, isNot(contains('4:4:4')));
      }

      final wire =
          jsonDecode(
                jsonEncode(
                  CheckpointService.createItemsFromQueue([
                    queueItem,
                  ]).single.toJson(),
                ),
              )
              as Map<String, dynamic>;
      final restored = CheckpointService.queueItemFromCheckpoint(
        CheckpointItem.fromJson(wire),
        config(OutputTarget.appleHeic),
        fallbackId: 'restored-photo',
        fallbackDir: '${temp.path}/out',
      );
      final description = describePhotoOutput(
        restored,
        planFor(restored, config(OutputTarget.appleHeic)..gainMap444 = false),
        actualResult: true,
      );
      expect(restored.completedPhotoOptions?.gainMap444, isTrue);
      expect(description.summary, isNot(contains('4:4:4')));
    },
  );

  test('redo-pending ISO previous result does not advertise 4:4:4', () {
    final queueItem = item()
      ..hdrKind = 'iso'
      ..status = QueueItemStatus.converted
      ..completedTarget = OutputTarget.appleHeic
      ..completedPhotoOptions = const PhotoOptions(
        outputTarget: OutputTarget.appleHeic,
        gainMap444: true,
      );
    final previousOutput = queueItem.outputPath;
    queueItem.publishedOutputPaths.add(previousOutput);
    queueItem.markTerminalForRedo();
    queueItem.outputPath = '${temp.path}/out/photo_new.heic';

    final description = describePhotoOutput(
      queueItem,
      planFor(queueItem, config(OutputTarget.appleHeic)..gainMap444 = false),
      actualResult: true,
    );

    expect(description.fullPath, previousOutput);
    expect(description.summary, isNot(contains('4:4:4')));
  });

  test(
    'completed non-ISO output does not present preference as measured sampling',
    () {
      final queueItem = item()
        ..hdrKind = 'apple'
        ..status = QueueItemStatus.converted
        ..completedTarget = OutputTarget.appleHeic
        ..completedPhotoOptions = const PhotoOptions(
          outputTarget: OutputTarget.appleHeic,
          gainMap444: true,
        );
      queueItem.publishedOutputPaths.add(queueItem.outputPath);

      final description = describePhotoOutput(
        queueItem,
        planFor(queueItem, config(OutputTarget.appleHeic)),
        actualResult: true,
      );

      expect(description.summary, isNot(contains('4:4:4')));
    },
  );
}
