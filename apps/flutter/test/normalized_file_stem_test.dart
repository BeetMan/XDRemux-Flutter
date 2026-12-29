import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/services/transfer/transfer_queue.dart';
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

  final still = File('../../../test-media/p0-2-verify/IMG_3715.HEIC');
  final movie = File('../../../test-media/p0-2-verify/IMG_3715.mov');
  testWidgets(
    'unreadable Android shares discard partial photos without copying unrelated videos',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-share-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _PickerPaths(temp);
      SharedPreferences.setMockInitialValues({});
      CheckpointService.resetForTesting();
      final messenger = tester.binding.defaultBinaryMessenger;
      const copies = MethodChannel('xdremux/file-import');
      final attempts = <String>[];
      messenger.setMockMethodCallHandler(copies, (call) async {
        expect(call.method, 'copyPhoto');
        final uri = call.arguments['uri'] as String;
        attempts.add(uri);
        await File(call.arguments['destPath'] as String).writeAsBytes([1]);
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(copies, null);
        PathProviderPlatform.instance = previous;
        CheckpointService.resetForTesting();
        temp.deleteSync(recursive: true);
      });
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      final state = tester.state<HomePageState>(find.byType(HomePage));
      await tester.runAsync(() async {
        await state.ingestPickedFiles([
          for (final name in [
            'other.mp4',
            'denied.heic',
            'photo_2',
            'denied.mov',
          ])
            (
              name: name,
              uri: Uri.parse('content://media/$name'),
              path: null,
              readBytes: null,
            ),
        ], source: 'android_share');
        await TransferQueue.withInputAccess(() async {});
        expect(attempts, ['content://media/denied.heic']);
        expect(state.queueItems, isEmpty);
        expect(await CheckpointService.load(), isNull);
        expect(temp.listSync(recursive: true).whereType<File>(), isEmpty);
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('2 个分享文件无法读取'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'gallery grants keep same-name photos distinct and checkpoint only usable picks',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-gallery-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _PickerPaths(temp);
      SharedPreferences.setMockInitialValues({
        'skipExisting': false,
        'outputDirectory': '${temp.path}/out',
      });
      await tester.runAsync(() async => CheckpointService.resetForTesting());
      final messenger = tester.binding.defaultBinaryMessenger;
      const copies = MethodChannel('xdremux/file-import');
      final requested = <String>[];
      messenger.setMockMethodCallHandler(copies, (call) async {
        expect(call.method, 'copyPhoto');
        final uri = call.arguments['uri'] as String;
        requested.add(uri);
        if (uri.endsWith('/3')) return null;
        final path = call.arguments['destPath'] as String;
        await (path.endsWith('.mov') ? movie : still).copy(path);
        return path;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(copies, null);
        PathProviderPlatform.instance = previous;
        CheckpointService.resetForTesting();
        temp.deleteSync(recursive: true);
      });
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      final state = tester.state<HomePageState>(find.byType(HomePage));
      PickedItem pick(int id, [String name = 'same.HEIC']) => (
        name: name,
        path: null,
        uri: Uri.parse('content://media/picker/$id'),
        readBytes: null,
      );
      await tester.runAsync(() async {
        await state.ingestPickedFiles([
          pick(1),
          pick(4, 'screenshot.png'),
          pick(3),
          pick(2),
        ], source: 'photo_picker');
        expect(
          requested,
          unorderedEquals([
            'content://media/picker/1',
            'content://media/picker/2',
            'content://media/picker/3',
          ]),
        );
        final paths = state.queueItems.map((item) => item.inputPath).toList();
        expect(paths, hasLength(2));
        expect(paths.map(pickedInputBucket).toSet(), hasLength(2));
        expect(
          state.queueItems.map((item) => item.fileName),
          everyElement('same.HEIC'),
        );
        await CheckpointService.pendingWritesForTesting.timeout(
          const Duration(seconds: 5),
        );
        final saved = await CheckpointService.load();
        expect(saved!.items.map((item) => item.inputPath), paths);
        await state.ingestPickedFiles([pick(2)], source: 'photo_picker');
        await TransferQueue.withInputAccess(() async {});
        expect(state.queueItems.map((item) => item.inputPath), paths);
        expect(paths.every((path) => File(path).existsSync()), isTrue);

        // The denied item has the same display name as its readable siblings.
        await state.ingestPickedFiles([
          pick(3),
          pick(5),
        ], source: 'android_share');
        await CheckpointService.pendingWritesForTesting;
        final afterShare = state.queueItems
            .map((item) => item.inputPath)
            .toList();
        expect(afterShare, hasLength(3));
        expect(afterShare.take(2), paths);
        expect(
          (await CheckpointService.load())!.items.map((i) => i.inputPath),
          afterShare,
        );
        await state.ingestPickedFiles([pick(3)], source: 'android_share');
        await TransferQueue.withInputAccess(() async {});
        expect(state.queueItems.map((item) => item.inputPath), afterShare);
        expect(afterShare.every((path) => File(path).existsSync()), isTrue);

        requested.clear();
        await state.ingestPickedFiles([
          pick(8, 'orphan.mov'),
          pick(7, 'live.mov'),
          pick(9, 'later.HEIC'),
          pick(6, 'live.HEIC'),
        ], source: 'android_share');
        await TransferQueue.withInputAccess(() async {});
        expect(requested, [
          'content://media/picker/9',
          'content://media/picker/6',
          'content://media/picker/7',
        ]);
        final live = state.queueItems.last;
        expect(live.hasAppleLivePair, isTrue);
        final copies = temp.listSync(recursive: true).whereType<File>();
        expect(
          copies.where((f) => f.path.endsWith('.mov')).single.path,
          live.appleLiveMoviePath,
        );
        final later = state.queueItems.firstWhere(
          (item) => item.fileName == 'later.HEIC',
        );
        expect(later.hasAppleLivePair, isFalse);
        requested.clear();
        await state.ingestPickedFiles([
          pick(7, 'live.mov'),
          pick(10, 'later.mov'),
        ], source: 'android_share');
        await TransferQueue.withInputAccess(() async {});
        expect(requested, ['content://media/picker/10']);
        expect(later.hasAppleLivePair, isTrue);
        expect(File(later.appleLiveMoviePath!).existsSync(), isTrue);
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !still.existsSync() || !movie.existsSync(),
  );

  testWidgets(
    'picking a queued document with its MOV completes while input access is busy',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('xdremux-picker-pair-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _PickerPaths(temp);
      SharedPreferences.setMockInitialValues({
        'skipExisting': false,
        'outputMode': 'apple',
        'outputDirectory': '${temp.path}/out',
      });
      CheckpointService.resetForTesting();
      addTearDown(() {
        PathProviderPlatform.instance = previous;
        CheckpointService.resetForTesting();
        temp.deleteSync(recursive: true);
      });
      await tester.pumpWidget(const XdRemuxApp());
      await tester.pumpAndSettle();
      final state = tester.state<HomePageState>(find.byType(HomePage));
      PickedItem pick(File file) => (
        name: file.uri.pathSegments.last,
        path: null,
        uri: Uri.parse('content://media/${file.uri.pathSegments.last}'),
        readBytes: file.readAsBytes,
      );
      await tester.runAsync(() async {
        await state.ingestPickedFiles([pick(still)], source: 'file_picker');
        expect(state.queueItems.single.hasAppleLivePair, isFalse);
        final id = state.queueItems.single.id;
        final release = Completer<void>();
        final busy = TransferQueue.withInputAccess(() => release.future);
        try {
          await state
              .ingestPickedFiles([
                pick(still),
                pick(movie),
              ], source: 'file_picker')
              .timeout(const Duration(seconds: 15));
        } finally {
          release.complete();
          await busy;
        }
        await TransferQueue.withInputAccess(() async {});
        expect(state.queueItems.single.id, id);
        expect(state.queueItems.single.hasAppleLivePair, isTrue);
        expect(File(state.queueItems.single.inputPath).existsSync(), isTrue);
        expect(state.queueIntakeCount, 0);
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    skip: !still.existsSync() || !movie.existsSync(),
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
