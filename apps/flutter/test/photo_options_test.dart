import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';

ConversionConfig configWithTarget(
  OutputTarget target, {
  int jpegQuality = 95,
  bool applePhotographicStyles = false,
  bool applePhotographicStyles3 = false,
  bool applePortrait = false,
  MotionPhotoMode motionPhotoDefaultMode = MotionPhotoMode.livePhotoPair,
  AppleLivePhotoDefaultPolicy appleLivePhotoDefaultPolicy =
      AppleLivePhotoDefaultPolicy.auto,
}) {
  final config = ConversionConfig(
    jpegQuality: jpegQuality,
    applePhotographicStyles: applePhotographicStyles,
    applePhotographicStyles3: applePhotographicStyles3,
    applePortrait: applePortrait,
    motionPhotoDefaultMode: motionPhotoDefaultMode,
    appleLivePhotoDefaultPolicy: appleLivePhotoDefaultPolicy,
  );
  config.outputTarget = target;
  return config;
}

QueueItem photoItem(
  String id, {
  bool appleLivePair = false,
  bool motionPhoto = false,
}) => QueueItem(
  id: id,
  inputPath: '/in/$id.heic',
  outputPath: '/out/$id.heic',
  appleLiveMoviePath: appleLivePair ? '/in/$id.mov' : null,
  motionPhoto: motionPhoto
      ? const MotionPhotoSummary(
          kind: 'androidMotionPhotoV1',
          stillBytes: 100,
          videoBytes: 200,
          streamCount: 1,
        )
      : null,
);

void main() {
  group('PhotoOptions inheritance and effective resolution', () {
    test(
      'group snapshots stay stable while mode-only overrides keep inheriting',
      () {
        final global = configWithTarget(OutputTarget.oppoHeic, jpegQuality: 95);
        final inherited = photoItem('inherited', appleLivePair: true);
        final customGroup = photoItem('custom-group', appleLivePair: true);
        final customAppleMode = photoItem(
          'custom-apple-mode',
          appleLivePair: true,
        );

        customGroup.updatePhotoOptions(
          global,
          (options) => options.copyWith(jpegQuality: 90),
        );
        customAppleMode.overrideAppleLivePhotoMode(
          AppleLivePhotoMode.appleLivePhoto,
        );

        global.outputTarget = OutputTarget.hdrJpeg;
        global.jpegQuality = 80;

        final inheritedResolution = resolveAndApplyPhotoSettings(
          global,
          inherited,
        );
        expect(inherited.hasCustomPhotoSettings, isFalse);
        expect(
          inheritedResolution.editConfig.outputTarget,
          OutputTarget.hdrJpeg,
        );
        expect(inheritedResolution.editConfig.jpegQuality, 80);
        expect(
          inheritedResolution.appleLivePhotoMode,
          AppleLivePhotoMode.googleJpeg,
        );
        expect(
          inheritedResolution.effectiveConfig.outputTarget,
          OutputTarget.hdrJpeg,
        );
        expect(inheritedResolution.preservesAppleLivePhoto, isFalse);

        final groupResolution = resolveAndApplyPhotoSettings(
          global,
          customGroup,
        );
        expect(customGroup.hasCustomPhotoSettings, isTrue);
        expect(groupResolution.editConfig.outputTarget, OutputTarget.oppoHeic);
        expect(groupResolution.editConfig.jpegQuality, 90);
        expect(
          groupResolution.appleLivePhotoMode,
          AppleLivePhotoMode.googleHeic,
        );
        expect(
          groupResolution.effectiveConfig.outputTarget,
          OutputTarget.oppoHeic,
        );

        final appleResolution = resolveAndApplyPhotoSettings(
          global,
          customAppleMode,
        );
        expect(appleResolution.editConfig.outputTarget, OutputTarget.hdrJpeg);
        expect(appleResolution.editConfig.jpegQuality, 80);
        expect(
          appleResolution.appleLivePhotoMode,
          AppleLivePhotoMode.appleLivePhoto,
        );
        expect(
          appleResolution.effectiveConfig.outputTarget,
          OutputTarget.appleHeic,
        );
        expect(appleResolution.preservesAppleLivePhoto, isTrue);
      },
    );

    test('mode-only edits do not create a conversion-options snapshot', () {
      final global = configWithTarget(OutputTarget.oppoHeic, jpegQuality: 95);
      final item = photoItem('motion-only', motionPhoto: true);
      item.overrideMotionPhotoMode(MotionPhotoMode.stillAndVideo);
      expect(item.motionPhotoModeOverride, MotionPhotoMode.stillAndVideo);
      expect(item.photoOptions, isNull);
      expect(item.appleLivePhotoModeOverride, isNull);

      global.outputTarget = OutputTarget.hdrJpeg;
      global.jpegQuality = 80;
      final resolution = resolveAndApplyPhotoSettings(global, item);
      expect(resolution.motionPhotoMode, MotionPhotoMode.stillAndVideo);
      expect(resolution.editConfig.outputTarget, OutputTarget.hdrJpeg);
      expect(resolution.editConfig.jpegQuality, 80);
    });

    test(
      'explicit follow-target remains distinct from a pinned global policy',
      () {
        const expectedModes = {
          OutputTarget.appleHeic: AppleLivePhotoMode.appleLivePhoto,
          OutputTarget.oppoHeic: AppleLivePhotoMode.googleHeic,
          OutputTarget.hdrJpeg: AppleLivePhotoMode.googleJpeg,
        };
        for (final entry in expectedModes.entries) {
          final global = configWithTarget(
            entry.key,
            appleLivePhotoDefaultPolicy:
                AppleLivePhotoDefaultPolicy.appleLivePhoto,
          );
          final inherited = photoItem(
            'inherited-${entry.key.name}',
            appleLivePair: true,
          );
          final explicitFollow = photoItem(
            'follow-${entry.key.name}',
            appleLivePair: true,
          )..followOutputTargetForAppleLivePhoto();

          final inheritedResolution = resolveAndApplyPhotoSettings(
            global,
            inherited,
          );
          expect(
            inheritedResolution.appleLivePhotoModeSelection,
            AppleLivePhotoModeSelection.appleLivePhoto,
          );
          expect(
            inheritedResolution.appleLivePhotoMode,
            AppleLivePhotoMode.appleLivePhoto,
          );
          expect(inheritedResolution.preservesAppleLivePhoto, isTrue);

          final followResolution = resolveAndApplyPhotoSettings(
            global,
            explicitFollow,
          );
          expect(
            followResolution.appleLivePhotoModeSelection,
            AppleLivePhotoModeSelection.followOutputTarget,
          );
          expect(followResolution.appleLivePhotoMode, entry.value);
          expect(followResolution.effectiveConfig.outputTarget, entry.key);
          expect(
            followResolution.preservesAppleLivePhoto,
            entry.value == AppleLivePhotoMode.appleLivePhoto,
          );
        }
      },
    );

    test(
      'hidden Apple edit values are preserved but stripped from effective config',
      () {
        final global = configWithTarget(
          OutputTarget.appleHeic,
          applePhotographicStyles: true,
          applePhotographicStyles3: true,
          applePortrait: true,
        );

        void expectStripped(QueueItem item) {
          final resolution = resolveAndApplyPhotoSettings(global, item);
          expect(resolution.editConfig.applePhotographicStyles, isTrue);
          expect(resolution.editConfig.applePhotographicStyles3, isTrue);
          expect(resolution.editConfig.applePortrait, isTrue);
          expect(resolution.effectiveConfig.applePhotographicStyles, isFalse);
          expect(resolution.effectiveConfig.applePhotographicStyles3, isFalse);
          expect(resolution.effectiveConfig.applePortrait, isFalse);
        }

        final oppoItem = photoItem('oppo');
        oppoItem.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.oppoHeic),
        );
        expectStripped(oppoItem);

        final jpegItem = photoItem('jpeg');
        jpegItem.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.hdrJpeg),
        );
        expectStripped(jpegItem);

        for (final mode in [
          AppleLivePhotoMode.googleHeic,
          AppleLivePhotoMode.googleJpeg,
        ]) {
          final googleItem = photoItem(
            'google-${mode.name}',
            appleLivePair: true,
          );
          googleItem.updatePhotoOptions(
            global,
            (options) => options.copyWith(jpegQuality: 90),
          );
          googleItem.overrideAppleLivePhotoMode(mode);
          expectStripped(googleItem);
        }

        oppoItem.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.appleHeic),
        );
        final appleResolution = resolveAndApplyPhotoSettings(global, oppoItem);
        expect(appleResolution.editConfig.applePhotographicStyles, isTrue);
        expect(appleResolution.editConfig.applePhotographicStyles3, isTrue);
        expect(appleResolution.editConfig.applePortrait, isTrue);
        expect(appleResolution.effectiveConfig.applePhotographicStyles, isTrue);
        expect(
          appleResolution.effectiveConfig.applePhotographicStyles3,
          isTrue,
        );
        expect(appleResolution.effectiveConfig.applePortrait, isTrue);
      },
    );

    test(
      'Styles 3 includes Styles 2 effectively without erasing the edit value',
      () {
        final global = configWithTarget(
          OutputTarget.appleHeic,
          applePhotographicStyles: true,
        );
        final item = photoItem('styles');
        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(applePhotographicStyles: false),
        );
        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(applePhotographicStyles3: true),
        );

        var resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.editConfig.applePhotographicStyles, isFalse);
        expect(resolution.editConfig.applePhotographicStyles3, isTrue);
        expect(resolution.effectiveConfig.applePhotographicStyles, isTrue);
        expect(resolution.effectiveConfig.applePhotographicStyles3, isTrue);

        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(applePhotographicStyles3: false),
        );
        resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.editConfig.applePhotographicStyles, isFalse);
        expect(resolution.editConfig.applePhotographicStyles3, isFalse);
        expect(resolution.effectiveConfig.applePhotographicStyles, isFalse);
        expect(resolution.effectiveConfig.applePhotographicStyles3, isFalse);
      },
    );

    test(
      'JPEG output makes embedded Motion Photo Live composition effectively still-only',
      () {
        final global = configWithTarget(OutputTarget.oppoHeic);
        final item = photoItem('motion', motionPhoto: true);

        var resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.motionPhotoMode, MotionPhotoMode.livePhotoPair);
        expect(
          resolution.effectiveMotionPhotoMode,
          MotionPhotoMode.livePhotoPair,
        );

        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.hdrJpeg),
        );
        resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.motionPhotoMode, MotionPhotoMode.livePhotoPair);
        expect(resolution.effectiveMotionPhotoMode, MotionPhotoMode.still);
        expect(resolution.effectiveConfig.outputTarget, OutputTarget.hdrJpeg);

        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.oppoHeic),
        );
        resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.motionPhotoMode, MotionPhotoMode.livePhotoPair);
        expect(
          resolution.effectiveMotionPhotoMode,
          MotionPhotoMode.livePhotoPair,
        );
        expect(resolution.effectiveConfig.outputTarget, OutputTarget.oppoHeic);
      },
    );

    test('restore-default clears all three independent override slots', () {
      final global = configWithTarget(OutputTarget.oppoHeic);
      final item = photoItem('restore', appleLivePair: true, motionPhoto: true);
      item.updatePhotoOptions(
        global,
        (options) => options.copyWith(jpegQuality: 70),
      );
      item.overrideAppleLivePhotoMode(AppleLivePhotoMode.stillOnly);
      item.overrideMotionPhotoMode(MotionPhotoMode.stillAndVideo);
      expect(item.hasCustomPhotoSettings, isTrue);

      item.resetPhotoSettings();
      expect(item.photoOptions, isNull);
      expect(item.appleLivePhotoModeOverride, isNull);
      expect(item.motionPhotoModeOverride, isNull);
      expect(item.hasCustomPhotoSettings, isFalse);

      final wire =
          jsonDecode(
                jsonEncode(
                  CheckpointService.createItemsFromQueue([
                    item,
                  ]).single.toJson(),
                ),
              )
              as Map<String, dynamic>;
      expect(wire['photoOptions'], isNull);
      expect(wire['appleLivePhotoModeOverride'], isNull);
      expect(wire['motionPhotoModeOverride'], isNull);

      final restartedGlobal = configWithTarget(
        OutputTarget.hdrJpeg,
        jpegQuality: 80,
        appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.googleJpeg,
      );
      final restored = CheckpointService.queueItemFromCheckpoint(
        CheckpointItem.fromJson(wire),
        restartedGlobal,
        fallbackId: 'restored',
      );
      final resolution = resolveAndApplyPhotoSettings(
        restartedGlobal,
        restored,
      );
      expect(restored.hasCustomPhotoSettings, isFalse);
      expect(resolution.editConfig.outputTarget, OutputTarget.hdrJpeg);
      expect(resolution.editConfig.jpegQuality, 80);
      expect(resolution.appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
    });
  });

  group('Checkpoint per-photo overrides', () {
    test(
      'new-format checkpoint round-trips snapshots, explicit modes and artifacts',
      () {
        final global = configWithTarget(OutputTarget.oppoHeic);
        const transferId = '33333333-3333-4333-8333-333333333333';
        const transferDir = '/xdremux_checkpoint_inputs/transfer-$transferId';
        final item = QueueItem(
          id: transferId,
          inputPath: '$transferDir/IMG_0001.HEIC',
          outputPath: '/receipt/out/IMG_0001.heic',
          appleLiveMoviePath: '$transferDir/IMG_0001.mov',
          motionPhoto: const MotionPhotoSummary(
            kind: 'androidMotionPhotoV1',
            stillBytes: 100,
            videoBytes: 200,
            streamCount: 1,
          ),
          completedTarget: OutputTarget.appleHeic,
        );
        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(
            outputTarget: OutputTarget.hdrJpeg,
            jpegQuality: 72,
            applePhotographicStyles: true,
            applePhotographicStyles3: true,
            applePortrait: true,
          ),
        );
        item.followOutputTargetForAppleLivePhoto();
        item.overrideMotionPhotoMode(MotionPhotoMode.still);

        final checkpointItem = CheckpointService.createItemsFromQueue([
          item,
        ]).single;
        final wire =
            jsonDecode(jsonEncode(checkpointItem.toJson()))
                as Map<String, dynamic>;
        expect(wire.containsKey('photoOptions'), isTrue);
        expect(wire.containsKey('motionPhotoModeOverride'), isTrue);
        expect(wire.containsKey('appleLivePhotoModeOverride'), isTrue);

        final restored = CheckpointItem.fromJson(wire);
        expect(restored.queueId, transferId);
        expect(restored.appleLiveMoviePath, '$transferDir/IMG_0001.mov');
        expect(restored.outputPath, '/receipt/out/IMG_0001.heic');
        expect(restored.completedTarget, 'appleHeic');
        expect(restored.photoOptions?.outputTarget, OutputTarget.hdrJpeg);
        expect(restored.photoOptions?.jpegQuality, 72);
        expect(restored.photoOptions?.applePhotographicStyles, isTrue);
        expect(restored.photoOptions?.applePhotographicStyles3, isTrue);
        expect(restored.photoOptions?.applePortrait, isTrue);
        expect(
          restored.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.followOutputTarget,
        );
        expect(restored.motionPhotoModeOverride, MotionPhotoMode.still);

        final restoredQueueItem = CheckpointService.queueItemFromCheckpoint(
          restored,
          global,
          fallbackId: 'fallback',
        );
        expect(restoredQueueItem.completedTarget, OutputTarget.appleHeic);
      },
    );

    test('terminal checkpoint refresh carries the execution target', () {
      final item = photoItem('execution-target')
        ..completedTarget = OutputTarget.appleHeic;
      final checkpoint = Checkpoint(
        header: CheckpointHeader(
          configHash: 'hash',
          totalJobs: 1,
          startedAt: DateTime.utc(2026),
          appVersion: 'test',
        ),
        items: [
          CheckpointItem(
            inputPath: item.inputPath,
            outputPath: item.outputPath,
          ),
        ],
      );
      item.status = QueueItemStatus.converted;
      item.outputPath = '/out/execution-target_iso.heic';
      item.finishedAt = DateTime.utc(2026, 1, 1);

      CheckpointService.updateItemStatus(
        checkpoint,
        item.inputPath,
        CheckpointItemStatus.converted,
        outputPath: item.outputPath,
        completedTarget: item.completedTarget?.name,
      );
      final updated = checkpoint.items.single;
      expect(updated.status, CheckpointItemStatus.converted);
      expect(updated.outputPath, '/out/execution-target_iso.heic');
      expect(updated.completedTarget, 'appleHeic');
      expect(updated.finishedAt, isNotNull);

      final wire = Checkpoint.fromJsonl(checkpoint.toJsonl())!;
      expect(wire.items.single.completedTarget, 'appleHeic');
    });

    test(
      'old-format checkpoint migrates legacy concrete modes as explicit choices',
      () {
        final legacyJson = jsonEncode({
          'type': 'item',
          'queueId': 'legacy-queue',
          'inputPath': '/in/legacy.heic',
          'outputPath': '/receipt/legacy-out.heic',
          'appleLiveMoviePath': '/in/legacy.mov',
          'status': 'converted',
          'inputSize': 1,
          'inputMtimeMs': 2,
          'motionPhotoMode': 'still',
          'appleLivePhotoMode': 'appleLivePhoto',
        });
        final checkpoint = Checkpoint.fromJsonl(
          '{"type":"header","configHash":"h","totalJobs":1,'
          '"startedAt":"2026-09-02T08:00:00Z","appVersion":"0.5.0"}\n'
          '$legacyJson\n',
        )!;
        final legacyItem = checkpoint.items.single;
        expect(legacyItem.photoOptions, isNull);
        expect(legacyItem.motionPhotoModeOverride, MotionPhotoMode.still);
        expect(
          legacyItem.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );

        final currentGlobal = configWithTarget(
          OutputTarget.hdrJpeg,
          appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.googleJpeg,
        );
        final restored = CheckpointService.queueItemFromCheckpoint(
          checkpoint.items.single,
          currentGlobal,
          fallbackId: 'restored-legacy',
        );
        expect(restored.inputPath, '/in/legacy.heic');
        expect(restored.appleLiveMoviePath, '/in/legacy.mov');
        expect(restored.outputPath, '/receipt/legacy-out.heic');
        expect(restored.motionPhotoModeOverride, MotionPhotoMode.still);
        expect(
          restored.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );

        final resolution = resolveAndApplyPhotoSettings(
          currentGlobal,
          restored,
        );
        expect(resolution.motionPhotoMode, MotionPhotoMode.still);
        expect(
          resolution.appleLivePhotoMode,
          AppleLivePhotoMode.appleLivePhoto,
        );
        expect(resolution.effectiveConfig.outputTarget, OutputTarget.appleHeic);
      },
    );

    test(
      'completed inherited items keep the recorded run mode after global changes',
      () {
        final completed = photoItem('completed', appleLivePair: true)
          ..status = QueueItemStatus.converted
          ..appleLivePhotoMode = AppleLivePhotoMode.googleJpeg
          ..completedTarget = OutputTarget.hdrJpeg
          ..outputPath = '/out/completed_MP.jpg';
        final wire =
            jsonDecode(
                  jsonEncode(
                    CheckpointService.createItemsFromQueue([
                      completed,
                    ]).single.toJson(),
                  ),
                )
                as Map<String, dynamic>;
        final checkpointItem = CheckpointItem.fromJson(wire);
        expect(checkpointItem.appleLivePhotoModeOverride, isNull);

        final restartedGlobal = configWithTarget(OutputTarget.appleHeic);
        final restored = CheckpointService.queueItemFromCheckpoint(
          checkpointItem,
          restartedGlobal,
          fallbackId: 'restored-completed',
        );
        expect(restored.status, QueueItemStatus.converted);
        expect(restored.appleLivePhotoModeOverride, isNull);
        expect(restored.appleLivePhotoMode, AppleLivePhotoMode.googleJpeg);
        expect(restored.completedTarget, OutputTarget.hdrJpeg);
        expect(restored.outputPath, '/out/completed_MP.jpg');
      },
    );

    test(
      'mixed checkpoint restart keeps inherited items dynamic and custom items stable',
      () {
        final inheritedItem = photoItem('inherit', appleLivePair: true);
        final customItem = photoItem('custom', appleLivePair: true);
        final originalGlobal = configWithTarget(OutputTarget.oppoHeic);
        customItem.updatePhotoOptions(
          originalGlobal,
          (options) => options.copyWith(outputTarget: OutputTarget.appleHeic),
        );
        customItem.overrideAppleLivePhotoMode(
          AppleLivePhotoMode.appleLivePhoto,
        );

        final checkpointItems = CheckpointService.createItemsFromQueue([
          inheritedItem,
          customItem,
        ]);
        final decodedItems = [
          for (final item in checkpointItems)
            CheckpointItem.fromJson(
              jsonDecode(jsonEncode(item.toJson())) as Map<String, dynamic>,
            ),
        ];
        expect(decodedItems[0].photoOptions, isNull);
        expect(decodedItems[0].appleLivePhotoModeOverride, isNull);
        expect(
          decodedItems[1].photoOptions?.outputTarget,
          OutputTarget.appleHeic,
        );
        expect(
          decodedItems[1].appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );

        final restartedGlobal = configWithTarget(
          OutputTarget.hdrJpeg,
          jpegQuality: 80,
          appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.googleHeic,
        );
        final restored = [
          for (var i = 0; i < decodedItems.length; i++)
            CheckpointService.queueItemFromCheckpoint(
              decodedItems[i],
              restartedGlobal,
              fallbackId: 'restored-$i',
            ),
        ];
        final inheritedResolution = resolveAndApplyPhotoSettings(
          restartedGlobal,
          restored[0],
        );
        expect(
          inheritedResolution.editConfig.outputTarget,
          OutputTarget.hdrJpeg,
        );
        expect(inheritedResolution.editConfig.jpegQuality, 80);
        expect(
          inheritedResolution.appleLivePhotoMode,
          AppleLivePhotoMode.googleHeic,
        );

        final customResolution = resolveAndApplyPhotoSettings(
          restartedGlobal,
          restored[1],
        );
        expect(
          customResolution.editConfig.outputTarget,
          OutputTarget.appleHeic,
        );
        expect(
          customResolution.appleLivePhotoMode,
          AppleLivePhotoMode.appleLivePhoto,
        );
        expect(
          customResolution.effectiveConfig.outputTarget,
          OutputTarget.appleHeic,
        );
      },
    );
  });
}
