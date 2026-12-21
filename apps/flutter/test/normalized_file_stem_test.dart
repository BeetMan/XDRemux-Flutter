import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/photo_execution.dart';

class _PickerPaths extends PathProviderPlatform {
  _PickerPaths(this.temp);
  final Directory temp;
  @override
  Future<String> getTemporaryPath() async => temp.path;
  @override
  Future<String> getApplicationSupportPath() async => '${temp.path}/support';
}

void main() {
  test(
    'cached picks preserve pairing names and isolate repeated picks',
    () async {
      final temp = await Directory.systemTemp.createTemp('xdremux-picks-');
      addTearDown(() => temp.delete(recursive: true));
      final paths = await Future.wait([
        createPickedCachePath(temp, 'IMG_3715.HEIC', 0),
        createPickedCachePath(temp, 'IMG_3715.mov', 1),
        createPickedCachePath(temp, 'IMG_3715.HEIC', 0),
      ]);
      expect(paths.map((path) => File(path).parent.path).toSet(), hasLength(3));
      expect(paths.map(normalizedFileStem), everyElement('img_3715'));
      expect(File(paths.first).uri.pathSegments.last, 'IMG_3715.HEIC');
    },
  );

  test(
    'same-name picks keep separate outputs across restore and target changes',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'xdremux-picker-output-',
      );
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _PickerPaths(temp);
      addTearDown(() async {
        PathProviderPlatform.instance = previous;
        await temp.delete(recursive: true);
      });
      final fallback = '${temp.path}/output';
      final config = ConversionConfig();
      final items = <QueueItem>[];
      for (var i = 0; i < 2; i++) {
        final path = await createPickedCachePath(temp, 'IMG_3715.HEIC', i);
        await File(path).writeAsBytes([i]);
        final input = await CheckpointService.materializeTemporaryInput(
          path,
          documentUri: Uri.parse('content://media/images/$i'),
        );
        expect(input, isNot(path));
        expect(normalizedFileStem(input), 'img_3715');
        items.add(
          QueueItem(
            id: 'photo-$i',
            inputPath: input,
            outputPath: config.outputPathFor(input, fallbackDir: fallback),
          ),
        );
      }

      List<String> targets(List<QueueItem> queue) {
        final plans = buildPhotoQueuePlanSnapshot(
          queue,
          config,
          fallbackDir: fallback,
        );
        expect(plans.plans.every((p) => p.executable), isTrue);
        final paths = plans.plans.map((p) => p.outputPath).toList();
        expect(paths.map((p) => File(p).parent.path).toSet(), hasLength(2));
        return paths;
      }

      final original = targets(items);
      await File(original.first).parent.create(recursive: true);
      await File(original.first).writeAsString('earlier output');
      final again = await createPickedCachePath(temp, 'IMG_3715.HEIC', 0);
      await File(again).writeAsBytes([7]);
      final copy = await CheckpointService.materializeTemporaryInput(
        again,
        documentUri: Uri.parse('content://media/images/0'),
      );
      expect(await File(copy).readAsBytes(), [7]);
      expect(await File(items.first.inputPath).readAsBytes(), [0]);
      final repeat = buildPhotoItemPlan(
        QueueItem(id: 'again', inputPath: copy, outputPath: ''),
        config,
        fallbackDir: fallback,
      );
      expect(repeat.outputPath, original.first);
      expect(repeat.outputExists, isTrue);
      final records = CheckpointService.createItemsFromQueue(items);
      final restored = [
        for (final record in records)
          CheckpointService.queueItemFromCheckpoint(
            CheckpointItem.fromJson(record.toJson()),
            config,
            fallbackId: 'restored',
            fallbackDir: fallback,
          ),
      ];
      expect(targets(restored), original);
      config.outputTarget = OutputTarget.hdrJpeg;
      expect(
        targets(restored),
        original.map((p) => p.replaceFirst(RegExp(r'\.heic$'), '.jpg')),
      );
      config.outputDirectory = '${temp.path}/custom';
      expect(
        targets(restored).map((p) => File(p).parent.parent.path),
        everyElement(Directory(config.outputDirectory!).path),
      );
    },
  );

  test('plain Live Photo names keep their original stem', () {
    expect(normalizedFileStem('/tmp/IMG_3715.HEIC'), 'img_3715');
    expect(normalizedFileStem(r'C:\photos\IMG_3715.mov'), 'img_3715');
  });

  test('timestamp-prefixed exports stay distinct when imported together', () {
    final movies = {
      for (final prefix in ['1797759105029518', '1797759105029519'])
        normalizedFileStem('/videos/${prefix}_IMG_3715_iso.mov'): prefix,
    };
    expect(movies, hasLength(2));
    for (final prefix in movies.values) {
      expect(
        movies[normalizedFileStem('/photos/${prefix}_IMG_3715_iso.HEIC')],
        prefix,
      );
    }
  });
}
