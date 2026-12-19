import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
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
}
