import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/photo_preview.dart';

QueueItem photo(String id, {String? kind}) => QueueItem(
  id: id,
  inputPath: '/source/$id.heic',
  outputPath: '/result/$id.heic',
  hdrKind: kind,
);

PreviewFrame frame({bool hdr = false, bool screen = true, int? id}) =>
    PreviewFrame(
      width: 1200,
      height: 1600,
      nativeId: id,
      displayHdr: screen,
      hasGainMap: hdr,
    );

Future<void> settled(PhotoPreviewController preview) async {
  if (!preview.loading && !preview.rendering) return;
  final done = Completer<void>();
  void listen() {
    if (!preview.loading && !preview.rendering) done.complete();
  }

  preview.addListener(listen);
  await done.future;
  preview.removeListener(listen);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only published stills may replace the original, including on redo', () {
    final item = photo('A');
    expect(previewOutputPath(item), isNull);
    item.status = QueueItemStatus.skippedExisting;
    expect(previewOutputPath(item), isNull);
    item.status = QueueItemStatus.converted;
    expect(previewOutputPath(item), isNull);
    final published = item.outputPath;
    item.publishedOutputPaths.add(published);
    expect(previewOutputPath(item), published);
    item.markTerminalForRedo();
    item.outputPath = '/future/next.jpg';
    expect(previewOutputPath(item), published);
    item.status = QueueItemStatus.failed;
    expect(previewRequestFor(item).previous, isTrue);
    expect(previewOutputPath(item), published);
    item.redoResultUsesInput = true;
    expect(previewOutputPath(item), isNull);
  });

  test('publishing refreshes even when replacing a file in place', () async {
    final item = photo('A');
    final reads = <String>[];
    final preview = PhotoPreviewController(
      decode: (path) async {
        reads.add(path);
        return frame(hdr: true);
      },
    );
    addTearDown(preview.dispose);
    preview.select(previewRequestFor(item));
    await settled(preview);
    expect(preview.role, PreviewRole.source);
    item.status = QueueItemStatus.converted;
    item.publishedOutputPaths.add(item.outputPath);
    item.finishedAt = DateTime(2026, 12, 26);
    preview.select(previewRequestFor(item));
    await settled(preview);
    expect(preview.role, PreviewRole.output);
    preview.select(previewRequestFor(item));
    item.finishedAt = DateTime(2026, 12, 27);
    preview.select(previewRequestFor(item));
    await settled(preview);
    expect(reads, [item.inputPath, item.outputPath, item.outputPath]);
    item.markTerminalForRedo();
    preview.select(previewRequestFor(item));
    await settled(preview);
    expect(preview.role, PreviewRole.previous);
  });

  test('missing or unreadable result falls back to the original', () async {
    final item = photo('A')..status = QueueItemStatus.converted;
    item.publishedOutputPaths.add(item.outputPath);
    final preview = PhotoPreviewController(
      decode: (path) async {
        if (path == item.outputPath) throw const FormatException('bad image');
        return frame();
      },
    );
    addTearDown(preview.dispose);
    preview.select(previewRequestFor(item));
    await settled(preview);
    expect(preview.outputUnavailable, isTrue);
    expect(preview.role, PreviewRole.source);
    expect(preview.frame?.aspect, .75);
  });

  test(
    'SDR display, direct HDR and a busy conversion never start a render',
    () async {
      final renders = <String>[];
      final preview = PhotoPreviewController(
        decode: (path) async =>
            frame(hdr: path.contains('native'), screen: !path.contains('sdr')),
        render: (input, output) async {
          renders.add(input);
          return true;
        },
      );
      addTearDown(preview.dispose);
      for (final item in [
        photo('sdr', kind: 'lhdr'),
        photo('native', kind: 'uhdr'),
        photo('busy', kind: 'uhdr')..status = QueueItemStatus.running,
        photo('ordinary', kind: 'sdr'),
      ]) {
        preview.select(previewRequestFor(item));
        await settled(preview);
        expect(preview.frame!.isHdr, item.id == 'native');
        expect(preview.role, PreviewRole.source);
      }
      expect(renders, isEmpty);
    },
  );

  test(
    'private HDR becomes a temporary preview only after an HDR decode',
    () async {
      for (final expanded in [true, false]) {
        final item = photo('A', kind: 'lhdr');
        String? scratch;
        final preview = PhotoPreviewController(
          decode: (path) async => frame(hdr: expanded && path == scratch),
          render: (input, output) async {
            scratch = output;
            await File(output).writeAsString('temporary');
            return true;
          },
        );
        addTearDown(preview.dispose);
        preview.select(previewRequestFor(item));
        await settled(preview);
        expect(scratch, isNotNull);
        expect(File(scratch!).parent.existsSync(), isFalse);
        expect(
          preview.role,
          expanded ? PreviewRole.hdrPreview : PreviewRole.source,
        );
        expect(preview.frame!.isHdr, expanded);
        expect(item.status, QueueItemStatus.pending);
        expect(item.publishedOutputPaths, isEmpty);
      }
    },
  );

  test(
    'paging cancels a render and only decodes the newest pending page',
    () async {
      final started = Completer<String>();
      final finish = Completer<bool>();
      final reads = <String>[];
      final preview = PhotoPreviewController(
        decode: (path) async {
          reads.add(path);
          return frame();
        },
        render: (input, output) {
          started.complete(output);
          return finish.future;
        },
      );
      addTearDown(preview.dispose);
      final first = photo('A', kind: 'uhdr');
      final last = photo('C');
      preview.select(previewRequestFor(first));
      final temp = await started.future;
      expect(preview.rendering, isTrue);
      expect(preview.frame, isNotNull);
      preview.select(previewRequestFor(photo('B')));
      preview.select(previewRequestFor(last));
      expect(preview.frame, isNull);
      finish.complete(true);
      await settled(preview);
      expect(preview.itemId, last.id);
      expect(reads, [first.inputPath, last.inputPath]);
      expect(File(temp).parent.existsSync(), isFalse);
    },
  );

  test(
    'a late decode is released on close without publishing a frame',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel(photoPreviewViewType);
      final released = Completer<int>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'release') released.complete(call.arguments as int);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final complete = Completer<PreviewFrame>();
      final preview = PhotoPreviewController(decode: (_) => complete.future);
      preview.select(previewRequestFor(photo('A')));
      preview.dispose();
      complete.complete(frame(id: 19));
      expect(await released.future, 19);
      expect(preview.frame, isNull);
    },
  );

  final sample = File(
    Platform.environment['XDREMUX_TRANSFER_QUEUE_FIXTURE'] ??
        '../../../test-media/p0-2-verify/IMG20260807144352.heic',
  ).absolute;
  test(
    'real ProXDR render passes core readback and leaves no result',
    () async {
      final item = QueueItem(
        id: 'sample',
        inputPath: sample.path,
        outputPath: '${sample.path}.unused',
        hdrKind: 'uhdr',
      );
      String? scratch;
      final preview = PhotoPreviewController(
        decode: (path) async {
          if (path == sample.path) return frame();
          scratch = path;
          return frame(hdr: XdRemuxFFI.verifyOutput(path));
        },
      );
      addTearDown(preview.dispose);
      preview.select(previewRequestFor(item));
      await settled(preview);
      expect(preview.role, PreviewRole.hdrPreview);
      expect(File(scratch!).parent.existsSync(), isFalse);
      expect(File(item.outputPath).existsSync(), isFalse);
      expect(item.publishedOutputPaths, isEmpty);
    },
    skip: !Platform.isMacOS || !sample.existsSync(),
  );
}
