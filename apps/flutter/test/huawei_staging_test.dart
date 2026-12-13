import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/services/huawei_staged_convert.dart';
import 'package:xdremux/services/xdremux_service.dart';

void main() {
  test('Huawei portrait failure after remux preserves existing target and cleans stage', () async {
    final dir = await Directory.systemTemp.createTemp('xdremux_hw_portrait_');
    try {
      final input = File('${dir.path}/in.heic')..writeAsStringSync('IN');
      final output = File('${dir.path}/out.heic')..writeAsStringSync('KEEP');

      final res = await convertHuaweiPortraitStaged(
        inputPath: input.path,
        outputPath: output.path,
        grainSeed: 7,
        styleFlags: 7,
        remuxPortrait: (_, stagedPath) {
          File(stagedPath).writeAsStringSync('REMUXED');
          return {'success': true};
        },
        verifyPortrait: (_) => true,
        attachStyleLayers: (_, stagedOut, _, _) {
          expect(stagedOut, isNot(output.path));
          return {
            'status': 'error',
            'stage': 'styles3',
            'message': 'native adapter crashed',
          };
        },
      );

      expect(res['success'], isFalse);
      expect(output.readAsStringSync(), 'KEEP');
      expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Huawei HDR styles3 failure does NOT fall back and preserves KEEP', () async {
    final dir = await Directory.systemTemp.createTemp('xdremux_hw_hdr_s3_');
    try {
      final input = File('${dir.path}/in.heic')..writeAsStringSync('IN_HDR');
      final output = File('${dir.path}/out.heic')..writeAsStringSync('KEEP');

      final res = await convertHuaweiHdrStaged(
        inputPath: input.path,
        outputPath: output.path,
        stillBytes: 0,
        grainSeed: 7,
        styleFlags: 7,
        attachStyleLayers: (stagedIn, stagedOut, _, _) {
          expect(stagedIn, isNot(output.path));
          expect(stagedOut, isNot(output.path));
          return {
            'status': 'error',
            'stage': 'styles3',
            'message': 'readback imageStats missing',
          };
        },
      );

      expect(res.containsKey('fallback'), isFalse);
      expect(res['success'], isFalse);
      expect(res['errorMessage'], contains('readback imageStats missing'));
      expect(output.readAsStringSync(), 'KEEP');
      expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Huawei HDR styles2 inapplicable allows fallback without touching KEEP', () async {
    final dir = await Directory.systemTemp.createTemp('xdremux_hw_hdr_s2_');
    try {
      final input = File('${dir.path}/in.heic')..writeAsStringSync('IN_HDR');
      final output = File('${dir.path}/out.heic')..writeAsStringSync('KEEP');

      final res = await convertHuaweiHdrStaged(
        inputPath: input.path,
        outputPath: output.path,
        stillBytes: 0,
        grainSeed: 7,
        styleFlags: 7,
        attachStyleLayers: (_, _, _, _) => {
          'status': 'error',
          'stage': 'styles2',
          'message': 'attach styles2: no tmap found',
        },
      );

      expect(res['fallback'], isTrue);
      expect(output.readAsStringSync(), 'KEEP');
      expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Huawei portrait & HDR defer commit to finalizeHuaweiStagedResult', () async {
    final dir = await Directory.systemTemp.createTemp('xdremux_hw_ok_');
    try {
      final input = File('${dir.path}/in.heic')..writeAsStringSync('ABCDEF');
      final output = File('${dir.path}/out.heic')..writeAsStringSync('OLD');

      final workerRes = await convertHuaweiHdrStaged(
        inputPath: input.path,
        outputPath: output.path,
        stillBytes: 3,
        grainSeed: 7,
        styleFlags: 7,
        attachStyleLayers: (stagedIn, stagedOut, _, _) {
          final raw = File(stagedIn).readAsStringSync();
          File(stagedOut).writeAsStringSync('$raw+STYLED');
          return {
            'status': 'attached',
            'added': ['styles-native', 'texture', 'mattes-person'],
          };
        },
      );

      expect(workerRes['success'], isTrue);
      expect(workerRes['stagedPath'], isA<String>());
      expect(File(workerRes['stagedPath'] as String).existsSync(), isTrue);
      expect(output.readAsStringSync(), 'OLD');

      final committed = await finalizeHuaweiStagedResult(
        workerResult: workerRes,
        outputPath: output.path,
        cancelled: false,
      );
      expect(committed['success'], isTrue);
      expect(committed.containsKey('stagedPath'), isFalse);
      expect(output.readAsStringSync(), 'ABC+STYLED');
      expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Huawei portrait & HDR cancel mid-attach preserves target, cleans stage, and allows retry', () async {
    Future<Map<String, dynamic>> runWorker({
      required bool portrait,
      required String inputPath,
      required String outputPath,
      required String payload,
      String? enteredFlagPath,
      String? releaseFlagPath,
    }) {
      return Isolate.run(() {
        Map<String, dynamic> fakeAttach(String _, String stagedOut, int _, int _) {
          if (enteredFlagPath != null && releaseFlagPath != null) {
            File(enteredFlagPath).writeAsStringSync('1');
            while (!File(releaseFlagPath).existsSync()) {
              sleep(const Duration(milliseconds: 5));
            }
          }
          File(stagedOut).writeAsStringSync(payload);
          return {
            'status': 'attached',
            'added': ['styles-native', 'texture', 'mattes-person'],
          };
        }

        if (portrait) {
          return convertHuaweiPortraitStaged(
            inputPath: inputPath,
            outputPath: outputPath,
            grainSeed: 7,
            styleFlags: 7,
            remuxPortrait: (_, stagedPath) {
              File(stagedPath).writeAsStringSync('REMUXED');
              return {'success': true};
            },
            verifyPortrait: (_) => true,
            attachStyleLayers: fakeAttach,
          );
        }
        return convertHuaweiHdrStaged(
          inputPath: inputPath,
          outputPath: outputPath,
          stillBytes: 3,
          grainSeed: 7,
          styleFlags: 7,
          attachStyleLayers: fakeAttach,
        );
      });
    }

    for (final portrait in [false, true]) {
      final dir = await Directory.systemTemp.createTemp('xdremux_hw_cancel_');
      try {
        final input = File('${dir.path}/in.heic')..writeAsStringSync('ABCDEF');
        final output = File('${dir.path}/out.heic')..writeAsStringSync('KEEP');
        final absentOut = File('${dir.path}/absent.heic');
        final enteredFlag = File('${dir.path}/.entered');
        final releaseFlag = File('${dir.path}/.release');
        const requestId = 'hw-cancel-retry-1';
        XdRemuxService.takeCancellation(requestId);

        final future = runWorker(
          portrait: portrait,
          inputPath: input.path,
          outputPath: output.path,
          payload: 'STYLED',
          enteredFlagPath: enteredFlag.path,
          releaseFlagPath: releaseFlag.path,
        );
        while (!enteredFlag.existsSync()) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        XdRemuxService.cancel(requestId);
        expect(XdRemuxService.isCancelled(requestId), isTrue);
        releaseFlag.writeAsStringSync('1');

        final workerRes = await future;
        enteredFlag.deleteSync();
        releaseFlag.deleteSync();
        expect(output.readAsStringSync(), 'KEEP');

        final cancelled = XdRemuxService.takeCancellation(requestId);
        expect(cancelled, isTrue);
        final finalized = await finalizeHuaweiStagedResult(
          workerResult: workerRes,
          outputPath: output.path,
          cancelled: cancelled,
          cancelledMessage: 'Cancelled',
        );
        expect(finalized['cancelled'], isTrue);
        expect(finalized['success'], isFalse);
        expect(output.readAsStringSync(), 'KEEP');
        expect(absentOut.existsSync(), isFalse);
        expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));

        // Retry same queue item id after cancellation now commits cleanly.
        expect(XdRemuxService.isCancelled(requestId), isFalse);
        final retryOut = portrait ? output.path : absentOut.path;
        final retryWorker = await runWorker(
          portrait: portrait,
          inputPath: input.path,
          outputPath: retryOut,
          payload: 'RETRY_STYLED',
        );
        final retryFinalized = await finalizeHuaweiStagedResult(
          workerResult: retryWorker,
          outputPath: retryOut,
          cancelled: XdRemuxService.takeCancellation(requestId),
        );
        expect(retryFinalized['success'], isTrue);
        expect(File(retryOut).readAsStringSync(), 'RETRY_STYLED');
        if (portrait) {
          expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path]));
        } else {
          expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path, output.path, absentOut.path]));
        }
      } finally {
        await dir.delete(recursive: true);
      }
    }
  });

  test('Huawei HDR cancelled fallback does not trigger fallback or alter absent target', () async {
    final dir = await Directory.systemTemp.createTemp('xdremux_hw_cancel_fb_');
    try {
      final input = File('${dir.path}/in.heic')..writeAsStringSync('IN_HDR');
      final output = File('${dir.path}/out.heic'); // absent target
      const requestId = 'hw-cancel-fb-1';
      XdRemuxService.cancel(requestId);

      final workerRes = await convertHuaweiHdrStaged(
        inputPath: input.path,
        outputPath: output.path,
        stillBytes: 0,
        grainSeed: 7,
        styleFlags: 7,
        attachStyleLayers: (_, _, _, _) => {
          'status': 'error',
          'stage': 'styles2',
          'message': 'attach styles2: no tmap found',
        },
      );

      final finalized = await finalizeHuaweiStagedResult(
        workerResult: workerRes,
        outputPath: output.path,
        cancelled: XdRemuxService.takeCancellation(requestId),
      );
      expect(finalized['cancelled'], isTrue);
      expect(finalized['fallback'], isNot(true));
      expect(output.existsSync(), isFalse);
      expect(dir.listSync().map((e) => e.path).toList(), unorderedEquals([input.path]));
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
