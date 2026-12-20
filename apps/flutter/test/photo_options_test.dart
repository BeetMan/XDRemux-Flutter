import 'dart:convert';
import 'dart:io';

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

CheckpointItem parseLegacyCheckpointItem(Map<String, Object?> itemJson) {
  final itemLine = jsonEncode({'type': 'item', ...itemJson});
  return Checkpoint.fromJsonl(
    '{"type":"header","configHash":"h","totalJobs":1,'
    '"startedAt":"2026-09-02T08:00:00Z","appVersion":"0.5.0"}\n'
    '$itemLine\n',
  )!.items.single;
}

CheckpointItem roundTripCheckpointItem(CheckpointItem item) =>
    CheckpointItem.fromJson(
      jsonDecode(jsonEncode(item.toJson())) as Map<String, dynamic>,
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

    test(
      'gainMap444 snapshots round-trip and legacy missing values inherit',
      () {
        final global = configWithTarget(OutputTarget.appleHeic)
          ..gainMap444 = true;
        final item = photoItem('gainmap');
        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(jpegQuality: 90),
        );
        expect(item.photoOptions?.gainMap444, isTrue);

        final wire = item.photoOptions!.toJson();
        expect(wire['gainMap444'], isTrue);
        final restored = PhotoOptions.fromJson(wire);
        expect(restored.gainMap444, isTrue);

        final explicitOff = PhotoOptions.fromJson({
          ...wire,
          'gainMap444': false,
        });
        expect(explicitOff.gainMap444, isFalse);
        final explicitConfig = global.copy()..gainMap444 = true;
        explicitOff.applyTo(explicitConfig);
        expect(explicitConfig.gainMap444, isFalse);

        final legacyJson = {...wire}..remove('gainMap444');
        final legacy = PhotoOptions.fromJson(legacyJson);
        expect(legacy.gainMap444, isNull);
        final legacyConfig = global.copy()..gainMap444 = true;
        legacy.applyTo(legacyConfig);
        expect(legacyConfig.gainMap444, isTrue);
      },
    );

    test(
      'gainMap444 is retained as an edit value but gated out of incompatible output',
      () {
        final global = configWithTarget(OutputTarget.appleHeic)
          ..gainMap444 = true;
        final item = photoItem('gainmap-gated');
        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.oppoHeic),
        );

        final resolution = resolveAndApplyPhotoSettings(global, item);
        expect(resolution.editConfig.gainMap444, isTrue);
        expect(resolution.effectiveConfig.gainMap444, isFalse);

        item.updatePhotoOptions(
          global,
          (options) => options.copyWith(outputTarget: OutputTarget.appleHeic),
        );
        final appleResolution = resolveAndApplyPhotoSettings(global, item);
        expect(appleResolution.editConfig.gainMap444, isTrue);
        expect(appleResolution.effectiveConfig.gainMap444, isTrue);
      },
    );

    test('clearing one mode override preserves the other override slots', () {
      final global = configWithTarget(OutputTarget.oppoHeic);
      final item = photoItem(
        'clear-mode',
        appleLivePair: true,
        motionPhoto: true,
      );
      item.updatePhotoOptions(
        global,
        (options) => options.copyWith(jpegQuality: 88),
      );
      item.overrideAppleLivePhotoMode(AppleLivePhotoMode.googleJpeg);
      item.overrideMotionPhotoMode(MotionPhotoMode.stillAndVideo);

      item.clearAppleLivePhotoModeOverride();
      expect(item.appleLivePhotoModeOverride, isNull);
      expect(item.motionPhotoModeOverride, MotionPhotoMode.stillAndVideo);
      expect(item.photoOptions?.jpegQuality, 88);
      expect(item.hasCustomPhotoSettings, isTrue);

      item.clearMotionPhotoModeOverride();
      expect(item.motionPhotoModeOverride, isNull);
      expect(item.photoOptions?.jpegQuality, 88);
      expect(item.hasCustomPhotoSettings, isTrue);
    });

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
        item,
        CheckpointItemStatus.converted,
      );
      final updated = checkpoint.items.single;
      expect(updated.status, CheckpointItemStatus.converted);
      expect(updated.outputPath, '/out/execution-target_iso.heic');
      expect(updated.completedTarget, 'appleHeic');
      expect(updated.finishedAt, isNotNull);

      final wire = Checkpoint.fromJsonl(checkpoint.toJsonl())!;
      expect(wire.items.single.completedTarget, 'appleHeic');
    });

    test('resume uses the modes in effect when each output was written', () {
      final pair = photoItem('pair', appleLivePair: true);
      final embedded = photoItem('embedded', motionPhoto: true);
      final items = [pair, embedded];
      final initial = configWithTarget(OutputTarget.appleHeic);
      for (final item in items) {
        resolveAndApplyPhotoSettings(initial, item);
      }
      final checkpoint = Checkpoint(
        header: CheckpointHeader(
          configHash: 'initial',
          totalJobs: items.length,
          startedAt: DateTime.utc(2026),
          appVersion: '0.4.8',
        ),
        items: CheckpointService.createItemsFromQueue(items),
      );
      final changed = configWithTarget(
        OutputTarget.oppoHeic,
        motionPhotoDefaultMode: MotionPhotoMode.still,
      );
      pair.outputPath = '/out/pair_MP.heic';
      for (final item in items) {
        resolveAndApplyPhotoSettings(changed, item);
        CheckpointService.updateItemStatus(
          checkpoint,
          item,
          CheckpointItemStatus.converted,
        );
      }
      final restored = Checkpoint.fromJsonl(checkpoint.toJsonl())!.items
          .map(
            (row) => CheckpointService.queueItemFromCheckpoint(
              row,
              initial,
              fallbackId: row.inputPath,
            ),
          )
          .toList();
      expect(restored.first.outputPath, pair.outputPath);
      expect(restored.first.appleLivePhotoMode, AppleLivePhotoMode.googleHeic);
      expect(restored.last.motionPhotoMode, MotionPhotoMode.still);
      expect(restored.every((item) => !item.hasCustomPhotoSettings), isTrue);
    });

    test(
      'same-name ordinary transfer receipts restore and replan into separate output dirs',
      () {
        const firstId = '55555555-5555-4555-8555-555555555555';
        const secondId = '66666666-6666-4666-8666-666666666666';
        final root = Directory.systemTemp.path.replaceAll(
          RegExp(r'[/\\]+$'),
          '',
        );
        String path(List<String> parts) =>
            [root, ...parts].join(Platform.pathSeparator);
        String inputPath(String id) =>
            path(['xdremux_checkpoint_inputs', 'transfer-$id', 'A.HEIC']);
        String receiptOutputDir(String id) =>
            path(['xdremux_transfer_outputs', id]);
        final fallbackDir = path(['mobile', 'output']);
        final config = configWithTarget(OutputTarget.oppoHeic);
        final records = [
          CheckpointItem(
            inputPath: inputPath(firstId),
            outputPath: path(['stale', 'A_iso.heic']),
            status: CheckpointItemStatus.pending,
          ),
          CheckpointItem(
            inputPath: inputPath(secondId),
            outputPath: path(['stale', 'A_iso.heic']),
            status: CheckpointItemStatus.failed,
          ),
        ];

        final restored = [
          for (final record in records)
            CheckpointService.queueItemFromCheckpoint(
              record,
              config,
              fallbackId: 'restored-${record.inputPath}',
              fallbackDir: fallbackDir,
            ),
        ];
        expect(restored[0].outputPath, isNot(restored[1].outputPath));
        for (var i = 0; i < restored.length; i++) {
          final id = i == 0 ? firstId : secondId;
          expect(
            File(restored[i].outputPath).parent.path,
            receiptOutputDir(id),
          );
          expect(
            File(restored[i].outputPath).uri.pathSegments.last,
            'A_iso.heic',
          );
        }

        String replanned(QueueItem item) {
          final resolution = resolveAndApplyPhotoSettings(config, item);
          return resolution.effectiveConfig.outputPathFor(
            item.inputPath,
            fallbackDir: fallbackDir,
            captureModeFolderName: item.captureModeFolderName,
            appleLivePhotoMode: resolution.appleLivePhotoMode,
            hasAppleLiveMovie: item.hasAppleLivePair,
            managedTransferLivePhoto: isTransferLivePhotoInput(
              item.inputPath,
              item.appleLiveMoviePath,
            ),
          );
        }

        var replannedPaths = [for (final item in restored) replanned(item)];
        expect(replannedPaths[0], isNot(replannedPaths[1]));
        expect(File(replannedPaths[0]).parent.path, receiptOutputDir(firstId));
        expect(File(replannedPaths[1]).parent.path, receiptOutputDir(secondId));

        config.outputTarget = OutputTarget.hdrJpeg;
        replannedPaths = [for (final item in restored) replanned(item)];
        expect(replannedPaths[0], isNot(replannedPaths[1]));
        for (var i = 0; i < replannedPaths.length; i++) {
          final id = i == 0 ? firstId : secondId;
          expect(File(replannedPaths[i]).parent.path, receiptOutputDir(id));
          expect(replannedPaths[i].toLowerCase().endsWith('.jpg'), isTrue);
        }

        final customDir = path(['custom-output']);
        config.outputDirectory = customDir;
        for (final item in restored) {
          expect(File(replanned(item)).parent.path, customDir);
        }
      },
    );

    test(
      'old-format ordinary still keeps inheriting instead of becoming custom',
      () {
        final legacyItem = parseLegacyCheckpointItem({
          'inputPath': '/in/static.heic',
          'outputPath': '/out/static.heic',
          'status': 'converted',
          'inputSize': 1,
          'inputMtimeMs': 2,
          'motionPhotoMode': 'livePhotoPair',
        });
        expect(legacyItem.photoOptions, isNull);
        expect(legacyItem.motionPhotoModeOverride, isNull);
        expect(legacyItem.appleLivePhotoModeOverride, isNull);

        final restored = CheckpointService.queueItemFromCheckpoint(
          legacyItem,
          configWithTarget(OutputTarget.hdrJpeg),
          fallbackId: 'restored-static',
        );
        expect(restored.hasCustomPhotoSettings, isFalse);

        final savedAgain = roundTripCheckpointItem(legacyItem);
        expect(savedAgain.photoOptions, isNull);
        expect(savedAgain.motionPhotoModeOverride, isNull);
        expect(savedAgain.appleLivePhotoModeOverride, isNull);
      },
    );

    test(
      'old-format embedded Motion Photo preserves only its legacy motion mode',
      () {
        final legacyItem = parseLegacyCheckpointItem({
          'inputPath': '/in/motion.heic',
          'outputPath': '/out/motion.heic',
          'status': 'converted',
          'inputSize': 1,
          'inputMtimeMs': 2,
          'motionPhoto': const {'kind': 'androidMotionPhotoV1'},
          'motionPhotoMode': 'still',
        });
        expect(legacyItem.motionPhotoModeOverride, MotionPhotoMode.still);
        expect(legacyItem.appleLivePhotoModeOverride, isNull);

        final global = configWithTarget(OutputTarget.oppoHeic);
        final restored = CheckpointService.queueItemFromCheckpoint(
          legacyItem,
          global,
          fallbackId: 'restored-motion',
        );
        final resolution = resolveAndApplyPhotoSettings(global, restored);
        expect(resolution.motionPhotoMode, MotionPhotoMode.still);

        final savedAgain = roundTripCheckpointItem(legacyItem);
        expect(savedAgain.motionPhotoModeOverride, MotionPhotoMode.still);
        expect(savedAgain.appleLivePhotoModeOverride, isNull);
      },
    );

    test(
      'old-format Apple Live pair preserves Apple mode without motion override',
      () {
        final legacyItem = parseLegacyCheckpointItem({
          'inputPath': '/in/live.heic',
          'outputPath': '/receipt/live-out.heic',
          'status': 'converted',
          'inputSize': 1,
          'inputMtimeMs': 2,
          'motionPhotoMode': 'livePhotoPair',
          'appleLiveMoviePath': '/in/live.mov',
          'appleLivePhotoMode': 'appleLivePhoto',
        });
        expect(legacyItem.motionPhotoModeOverride, isNull);
        expect(
          legacyItem.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );

        final currentGlobal = configWithTarget(
          OutputTarget.hdrJpeg,
          appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.googleJpeg,
        );
        final restored = CheckpointService.queueItemFromCheckpoint(
          legacyItem,
          currentGlobal,
          fallbackId: 'restored-legacy-live',
        );
        expect(restored.outputPath, '/receipt/live-out.heic');
        expect(restored.motionPhotoModeOverride, isNull);
        expect(
          restored.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );

        final resolution = resolveAndApplyPhotoSettings(
          currentGlobal,
          restored,
        );
        expect(
          resolution.appleLivePhotoMode,
          AppleLivePhotoMode.appleLivePhoto,
        );
        expect(resolution.effectiveConfig.outputTarget, OutputTarget.appleHeic);

        final savedAgain = roundTripCheckpointItem(legacyItem);
        expect(savedAgain.motionPhotoModeOverride, isNull);
        expect(
          savedAgain.appleLivePhotoModeOverride,
          AppleLivePhotoModeSelection.appleLivePhoto,
        );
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

    test('redo result snapshots survive checkpoint restart', () {
      final item = photoItem('redo')
        ..status = QueueItemStatus.converted
        ..completedTarget = OutputTarget.appleHeic
        ..outputPath = '/out/redo-old.heic'
        ..publishedOutputPaths.add('/out/redo-old.heic');
      item.markTerminalForRedo();
      // Re-planning a pending redo intentionally points outputPath at the
      // future output; the previous artifact must not be lost with it.
      item.outputPath = '/out/redo-new.jpg';

      final wire =
          jsonDecode(
                jsonEncode(
                  CheckpointService.createItemsFromQueue([
                    item,
                  ]).single.toJson(),
                ),
              )
              as Map<String, dynamic>;
      expect(wire['redoResultPath'], '/out/redo-old.heic');
      expect(wire['redoResultUsesInput'], isFalse);

      final checkpointItem = CheckpointItem.fromJson(wire);
      final restored = CheckpointService.queueItemFromCheckpoint(
        checkpointItem,
        configWithTarget(OutputTarget.hdrJpeg),
        fallbackId: 'restored-redo',
      );
      expect(restored.redoPending, isTrue);
      expect(restored.hasRedoResult, isTrue);
      expect(restored.redoResultPath, '/out/redo-old.heic');
      expect(restored.redoResultUsesInput, isFalse);
      expect(restored.outputPath, isNot('/out/redo-old.heic'));
    });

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
