import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/services/xdremux_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'legacy flat Live Photo records reserve the recovered PVT and all members',
    () {
      final root = Directory.systemTemp.createTempSync('xdremux-upgrade-pvt-');
      addTearDown(() => root.deleteSync(recursive: true));
      final config = ConversionConfig(
        outputDirectory: root.path,
        livePhotoBundle: true,
        skipExisting: false,
      );
      final flat = File.fromUri(root.uri.resolve('A_iso.heic')).path;
      final still = livePhotoBundledPath(flat);
      final bundle = livePhotoBundleDir(still)!;
      File(still).createSync(recursive: true);
      for (final id in ['one', 'two']) {
        File.fromUri(root.uri.resolve('$id/A.jpg')).createSync(recursive: true);
      }
      File(livePhotoMoviePath(still)).createSync();
      File.fromUri(
        Directory(bundle).uri.resolve('metadata.plist'),
      ).createSync();
      final motion = <String, dynamic>{
        'kind': 'androidMotionPhotoV1',
        'stillBytes': 100,
        'videoBytes': 200,
        'streamCount': 1,
        'hasAudio': false,
      };
      QueueItem restore(
        String id,
        CheckpointItemStatus status, {
        List<String> history = const [],
      }) => CheckpointService.queueItemFromCheckpoint(
        CheckpointItem(
          inputPath: File.fromUri(root.uri.resolve('$id/A.jpg')).path,
          outputPath: flat,
          status: status,
          motionPhoto: motion,
          legacyOutputPaths: history,
        ),
        config,
        fallbackId: id,
      );
      for (final status in [
        CheckpointItemStatus.converted,
        CheckpointItemStatus.skippedExisting,
      ]) {
        final owner = restore('one', status);
        final members = [
          bundle,
          still,
          livePhotoMoviePath(still),
          File.fromUri(Directory(bundle).uri.resolve('metadata.plist')).path,
        ];
        expect(owner.outputPath, still);
        expect(owner.legacyOutputPaths, unorderedEquals(members));
        expect(owner.publishedOutputPaths, isEmpty);
        final other = restore('two', CheckpointItemStatus.pending);
        final plan = buildPhotoQueuePlanSnapshot([
          owner,
          other,
        ], config).byItemId[other.id]!;
        expect(
          plan.blockers.any(
            (b) =>
                b.kind == PhotoPlanBlockKind.protectedOutput &&
                b.otherItemId == owner.id,
          ),
          isTrue,
          reason: [
            plan.artifacts.map((a) => a.path),
            plan.blockers.map((b) => b.kind),
          ].toString(),
        );
        expect(
          restore('one', status, history: [flat]).legacyOutputPaths,
          containsAll(members),
        );
      }
    },
  );

  test('0.4.8 preferences survive load, save and a second launch', () async {
    const old = <String, Object>{
      'language': 'english',
      'family': 'auto',
      'backend': 'rust',
      'outputMode': 'apple',
      'outputDirectory': '/custom',
      'oppoCompatibility': 'off',
      'oppoCameraTail': 'watermark',
      'applePhotographicStyles': true,
      'applePortrait': true,
      'skipExisting': false,
      'maxConcurrentJobs': 3,
      'fileNameSuffix': '_old',
      'categorizeOutputByMode': true,
      'hardwareEncode': true,
      'motionPhotoDefaultMode': 'still',
      'livePhotoBundle': false,
    };
    SharedPreferences.setMockInitialValues(old);
    final config = await XdRemuxService.loadConfig();
    expect(config.outputTarget, OutputTarget.appleHeic);
    expect(config.jpegQuality, 95);
    expect(config.gainMap444, isFalse);
    expect(
      config.appleLivePhotoDefaultPolicy,
      AppleLivePhotoDefaultPolicy.auto,
    );
    await XdRemuxService.saveConfig(config);
    final prefs = await SharedPreferences.getInstance();
    for (final entry in old.entries) {
      expect(prefs.get(entry.key), entry.value, reason: entry.key);
    }
    SharedPreferences.setMockInitialValues({
      for (final key in prefs.getKeys()) key: prefs.get(key)!,
    });
    expect((await XdRemuxService.loadConfig()).toJson(), config.toJson());
  });

  test(
    '0.4.8 split output stays protected while redoing as JPEG across restarts',
    () async {
      final root = Directory.systemTemp.createTempSync('xdremux-upgrade-');
      addTearDown(() => root.deleteSync(recursive: true));
      // The chosen folder includes a trailing separator, the old file paths do not.
      final out = Directory.fromUri(root.uri.resolve('out/'))..createSync();
      final config = ConversionConfig(
        outputDirectory: out.path,
        skipExisting: false,
      );
      final still = File.fromUri(out.uri.resolve('A_iso.heic'))
        ..writeAsStringSync('OLD');
      final video = File.fromUri(out.uri.resolve('A_iso.motion.mp4'))
        ..writeAsStringSync('VIDEO');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => root.path,
          );
      CheckpointService.resetForTesting();
      addTearDown(CheckpointService.resetForTesting);

      // 0.4.8 had neither a queue ID nor a published file inventory. Its
      // motionPhotoMode was present even on stills. Keep the old wire format
      // independent of the current checkpoint serializer.
      Map<String, Object> record(String name, {bool converted = false}) {
        final source = File.fromUri(root.uri.resolve(name))
          ..writeAsStringSync('INPUT');
        return {
          'type': 'item',
          'inputPath': source.path,
          'outputPath': still.path,
          'status': converted ? 'converted' : 'pending',
          'inputSize': source.lengthSync(),
          'inputMtimeMs': source.lastModifiedSync().millisecondsSinceEpoch,
          if (converted)
            'motionPhoto': {
              'kind': 'androidMotionPhotoV1',
              'stillBytes': 100,
              'videoBytes': 200,
              'streamCount': 1,
              'hasAudio': false,
            },
          'motionPhotoMode': converted ? 'stillAndVideo' : 'livePhotoPair',
        };
      }

      final records = [
        record('A.jpg', converted: true),
        record('A.heic'),
        record('lost.heic'),
        record('changed.heic'),
      ];
      File.fromUri(root.uri.resolve('lost.heic')).deleteSync();
      File.fromUri(
        root.uri.resolve('changed.heic'),
      ).writeAsStringSync('REPLACED');
      final file = File.fromUri(root.uri.resolve('xdremux_checkpoint.jsonl'));
      file.writeAsStringSync(
        [
          jsonEncode({
            'type': 'header',
            'totalJobs': records.length,
            'appVersion': '0.4.8',
            'startedAt': '2026-11-28T00:00:00.000Z',
          }),
          ...records.map(jsonEncode),
        ].join('\n'),
      );
      final legacy = (await CheckpointService.load())!;
      expect(legacy.items.map(CheckpointService.isSourceUnchanged), [
        true,
        true,
        false,
        false,
      ]);
      List<QueueItem> restore(Checkpoint cp) => [
        for (final item in cp.items.where(CheckpointService.isSourceUnchanged))
          CheckpointService.queueItemFromCheckpoint(
            item,
            config,
            fallbackId: item.inputPath,
          ),
      ];
      void checkProtection(List<QueueItem> queue, {String? newResult}) {
        final owner = queue.first;
        expect(canUseOutputResult(owner), newResult != null);
        expect(
          currentOutputFilePaths(owner),
          newResult == null ? [still.path, video.path] : [newResult],
        );
        final snapshot = buildPhotoQueuePlanSnapshot(queue, config);
        final plan = snapshot.byItemId[queue.last.id]!;
        expect(
          plan.blockers.any(
            (b) =>
                b.kind == PhotoPlanBlockKind.protectedOutput &&
                b.otherItemId == owner.id,
          ),
          isTrue,
        );
      }

      final queue = restore(legacy);
      expect(queue.last.hasCustomPhotoSettings, isFalse);
      checkProtection(queue);
      queue.first
        ..photoOptions = const PhotoOptions(outputTarget: OutputTarget.hdrJpeg)
        ..overrideMotionPhotoMode(MotionPhotoMode.still)
        ..markTerminalForRedo();
      queue.first.outputPath = buildPhotoItemPlan(
        queue.first,
        config,
      ).outputPath;
      expect(queue.first.outputPath, endsWith('A_iso.jpg'));
      checkProtection(queue);

      await CheckpointService.save(
        Checkpoint(
          header: legacy.header,
          items: CheckpointService.createItemsFromQueue(queue),
        ),
        requirePersistence: true,
      );
      CheckpointService.resetForTesting();
      final reopened = restore((await CheckpointService.load())!);
      expect(reopened, hasLength(2));
      expect(reopened.first.motionPhotoMode, MotionPhotoMode.still);
      expect(
        reopened.first.completedMotionPhotoMode,
        MotionPhotoMode.stillAndVideo,
      );
      checkProtection(reopened);
      reopened.first.status = QueueItemStatus.failed;
      checkProtection(reopened);

      // A successful redo only grants actions on the new JPEG. Neither
      // historical file can be reused by the other A after another launch.
      final jpeg = reopened.first.outputPath;
      File(jpeg).writeAsStringSync('NEW');
      final saved = Checkpoint(
        header: legacy.header,
        items: CheckpointService.createItemsFromQueue(reopened),
      );
      reopened.first
        ..clearRedoResult()
        ..status = QueueItemStatus.converted
        ..completedMotionPhotoMode = MotionPhotoMode.still
        ..publishedOutputPaths.add(jpeg);
      CheckpointService.updateItemStatus(
        saved,
        reopened.first,
        CheckpointItemStatus.converted,
      );
      final afterSuccess = restore(Checkpoint.fromJsonl(saved.toJsonl())!);
      expect(afterSuccess.first.publishedOutputPaths, [jpeg]);
      expect(afterSuccess.first.legacyOutputPaths, [still.path, video.path]);
      checkProtection(afterSuccess, newResult: jpeg);
    },
  );

  const formerHome =
      '/var/mobile/Containers/Data/Application/12A3B456-78C9-0D12-E345-6789ABCDEF01';
  const inputs = 'Library/Application Support/xdremux_checkpoint_inputs';
  const receipt = '12345678-1234-1234-1234-123456789abc';
  const inbox = '$inputs/transfer-$receipt';
  const outputs =
      'Library/Application Support/xdremux_transfer_outputs/$receipt';

  test('iOS relocation preserves picker files and leaves user paths alone', () {
    final home = Directory.systemTemp.createTempSync('xdremux-ios-');
    addTearDown(() => home.deleteSync(recursive: true));
    const picker = '$inputs/11223344/IMG_01.HEIC';
    final still = File('${home.path}/$picker')
      ..createSync(recursive: true)
      ..writeAsStringSync('ORIGINAL');
    const external = '/private/var/mobile/Library/Mobile Documents/IMG_01.HEIC';
    const custom = '$formerHome/Documents/output-backup/IMG_01.heic';
    final raw = [
      jsonEncode({'type': 'header', 'totalJobs': 2, 'appVersion': '0.4.8'}),
      jsonEncode({
        'type': 'item',
        'inputPath': '$formerHome/$picker',
        'inputSize': still.lengthSync(),
        'inputMtimeMs': still.lastModifiedSync().millisecondsSinceEpoch,
        'outputPath': '$formerHome/Documents/output/IMG_01_iso.heic',
        'status': 'converted',
        'motionPhotoMode': 'livePhotoPair',
      }),
      jsonEncode({
        'type': 'item',
        'status': 'pending',
        'inputPath': external,
        'outputPath': custom,
      }),
    ].join('\n');
    expect(
      Checkpoint.fromJsonl(raw)!.items.first.inputPath,
      '$formerHome/$picker',
    );
    final restored = Checkpoint.fromJsonl(raw, iosHome: home.path)!;
    expect(CheckpointService.isSourceUnchanged(restored.items.first), isTrue);
    expect(
      restored.items.first.outputPath,
      '${home.path}/Documents/output/IMG_01_iso.heic',
    );
    expect(restored.items.last.inputPath, external);
    expect(restored.items.last.outputPath, custom);
    still.writeAsStringSync('CHANGED');
    expect(CheckpointService.isSourceUnchanged(restored.items.first), isFalse);
  });

  test(
    'iOS relocation keeps a received pair and the previous output together',
    () {
      final home = Directory.systemTemp.createTempSync('xdremux-ios-live-');
      addTearDown(() => home.deleteSync(recursive: true));
      final bucket = Directory('${home.path}/$inbox')
        ..createSync(recursive: true);
      File('${bucket.path}/A.HEIC').writeAsBytesSync([1, 2]);
      final movie = File('${bucket.path}/A.MOV')..writeAsBytesSync([3, 4, 5]);
      File('${bucket.path}/receipt.json').writeAsStringSync(
        jsonEncode({
          'id': receipt,
          'name': 'A.pvt.zip',
          'size': 100,
          'still': {'name': 'A.HEIC', 'size': 2},
          'movie': {'name': 'A.MOV', 'size': 3},
        }),
      );
      const oldProduct = '$formerHome/$outputs/A_MP.jpg';
      final wire = [
        jsonEncode({'type': 'header', 'totalJobs': 1}),
        jsonEncode({
          'type': 'item',
          'inputPath': '$formerHome/$inbox/A.HEIC',
          'appleLiveMoviePath': '$formerHome/$inbox/A.MOV',
          'status': 'failed',
          'outputPath': '$formerHome/$outputs/A_iso.heic',
          'redoPending': true,
          'redoResultPath': oldProduct,
          'completedAppleLivePhotoMode': 'googleJpeg',
          'publishedOutputPaths': [oldProduct],
        }),
      ].join('\n');
      final moved = Checkpoint.fromJsonl(wire, iosHome: home.path)!;
      final next = Checkpoint.fromJsonl(moved.toJsonl())!.items.single;
      expect(CheckpointService.isSourceUnchanged(next), isTrue);
      expect(next.appleLiveMoviePath, movie.path);
      expect(next.outputPath, '${home.path}/$outputs/A_iso.heic');
      final item = CheckpointService.queueItemFromCheckpoint(
        next,
        ConversionConfig(),
        fallbackId: 'transfer-$receipt',
      );
      expect(resultOutputPathFor(item), '${home.path}/$outputs/A_MP.jpg');
      expect(canUseOutputResult(item), isTrue);
      movie.deleteSync();
      expect(CheckpointService.isSourceUnchanged(next), isFalse);
    },
  );
}
