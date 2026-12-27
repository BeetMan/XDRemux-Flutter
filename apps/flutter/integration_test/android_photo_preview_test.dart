import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/photo_preview.dart';

/// Stage an OPPO ProXDR original and an iPhone ISO HEIC in the test
/// app's files directory. The platform decoder reads both inputs
/// and any temporary ISO JPEG produced by the real Android Rust library.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const directory = String.fromEnvironment('XDREMUX_PREVIEW_DIR');
  for (final (name, kind) in [('portrait', 'uhdr'), ('standard', 'iso')]) {
    testWidgets('Android ImageDecoder reads the gain map for $name', (
      tester,
    ) async {
      final input = '$directory/$name.heic';
      final item = QueueItem(
        id: name,
        inputPath: input,
        outputPath: '$directory/$name-output.jpg',
        hdrKind: kind,
      );
      expect(File(input).existsSync(), isTrue);
      final done = Completer<void>();
      bool direct = false;
      int? primaryId;
      String? temporary;
      bool jpegVerified = false;
      bool nativeGainMap = false;
      final preview = PhotoPreviewController(
        decode: (path) async {
          final frame = await decodePreview(path);
          if (frame == null) return null;
          if (path != input) {
            temporary = path;
            jpegVerified = XdRemuxFFI.verifyHdrJpegOutput(path);
            nativeGainMap = frame.nativeId != null && frame.hasGainMap;
            return frame;
          }
          direct = frame.hasGainMap;
          primaryId = frame.nativeId;
          if (direct || frame.displayHdr) return frame;
          // An SDR emulator can exercise the render path by supplying the
          // capability signal for the input only. Readback remains unmodified.
          return PreviewFrame(
            width: frame.width,
            height: frame.height,
            nativeId: frame.nativeId,
            image: frame.image,
            displayHdr: true,
          );
        },
      );
      addTearDown(preview.dispose);
      preview.addListener(() {
        if (!preview.loading && !preview.rendering) done.complete();
      });
      preview.select(previewRequestFor(item));
      await done.future;
      expect(preview.frame, isNotNull);
      if (!direct && primaryId != null) {
        expect(temporary, isNull);
        expect(preview.frame!.nativeId, primaryId);
        expect(preview.frame!.hasGainMap, isTrue);
        expect(preview.role, PreviewRole.hdrPreview);
      } else if (!direct) {
        expect(temporary, endsWith('.jpg'));
        expect(jpegVerified, isTrue);
        expect(nativeGainMap, isTrue);
        expect(File(temporary!).parent.existsSync(), isFalse);
      }
      expect(item.status, QueueItemStatus.pending);
      expect(item.publishedOutputPaths, isEmpty);
      expect(File(item.outputPath).existsSync(), isFalse);
    }, skip: !Platform.isAndroid || directory.isEmpty);
  }

  testWidgets(
    'legacy 4:4:4 HEIC remains viewable when the codec rejects the map',
    (tester) async {
      final image = await decodePreview('$directory/legacy444.heic');
      expect(image, isNotNull);
      addTearDown(image!.dispose);
      expect(image.width, greaterThan(512));
      expect(image.height, greaterThan(image.width));
      if (!image.hasGainMap) expect(image.isHdr, isFalse);
    },
    skip: !Platform.isAndroid || directory.isEmpty,
  );
}
