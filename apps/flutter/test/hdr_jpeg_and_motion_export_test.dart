import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/plan_admission.dart';

void main() {
  group('OutputContainer & AppleLivePhotoMode config', () {
    test('defaults stay HEIC and Google HEIC for legacy JSON configs', () {
      final legacy = ConversionConfig.fromJson(const {'outputMode': 'apple'});
      expect(legacy.outputContainer, OutputContainer.heic);
      expect(legacy.appleLivePhotoDefaultMode, AppleLivePhotoMode.googleHeic);

      final roundTrip = ConversionConfig.fromJson(
        ConversionConfig(
          outputContainer: OutputContainer.jpeg,
          appleLivePhotoDefaultMode: AppleLivePhotoMode.googleJpeg,
        ).toJson(),
      );
      expect(roundTrip.outputContainer, OutputContainer.jpeg);
      expect(roundTrip.appleLivePhotoDefaultMode, AppleLivePhotoMode.googleJpeg);
    });

    test('outputPathFor uses actual container and Motion Photo suffix', () {
      final cfg = ConversionConfig(
        outputDirectory: '/tmp/out',
        fileNameSuffix: '_iso',
      );
      expect(
        cfg.outputPathFor('/tmp/in/IMG_0001.HEIC'),
        '/tmp/out/IMG_0001_iso.heic',
      );
      expect(
        cfg.outputPathFor(
          '/tmp/in/IMG_0001.HEIC',
          container: OutputContainer.jpeg,
        ),
        '/tmp/out/IMG_0001_iso.jpg',
      );
      expect(
        cfg.outputPathFor(
          '/tmp/in/IMG_3715.HEIC',
          appleLivePhotoMode: AppleLivePhotoMode.googleHeic,
          hasAppleLiveMovie: true,
        ),
        '/tmp/out/IMG_3715_MP.heic',
      );
      expect(
        cfg.outputPathFor(
          '/tmp/in/IMG_3715.HEIC',
          appleLivePhotoMode: AppleLivePhotoMode.googleJpeg,
          hasAppleLiveMovie: true,
        ),
        '/tmp/out/IMG_3715_MP.jpg',
      );
      expect(
        cfg.outputPathFor(
          '/tmp/in/IMG_3715.HEIC',
          container: OutputContainer.jpeg,
          appleLivePhotoMode: AppleLivePhotoMode.stillOnly,
          hasAppleLiveMovie: true,
        ),
        '/tmp/out/IMG_3715_iso.jpg',
      );
    });

    test('config hash distinguishes HEIC vs JPEG container', () {
      final heicHash = CheckpointService.computeConfigHash(
        ConversionConfig(outputContainer: OutputContainer.heic),
      );
      final jpegHash = CheckpointService.computeConfigHash(
        ConversionConfig(outputContainer: OutputContainer.jpeg),
      );
      expect(heicHash, isNot(jpegHash));
    });

    test('planRefusal surfaces JPEG container conflict refusals', () {
      final refusal = planRefusal({
        'success': true,
        'convertible': false,
        'refusalKind': 'request',
        'convertError':
            'dual-layer HDR JPEG does not support Apple Photographic Styles or Portrait layers',
        'classification': {'hdrKind': 'uhdr'},
        'output': {'container': 'jpeg', 'lossy': true},
      });
      expect(refusal, isNotNull);
      expect(refusal!.kind, PlanRefusalKind.request);
      expect(refusal.reason, contains('dual-layer HDR JPEG'));
    });
  });

  group('Task A & B FFI integration (local sample gate)', () {
    const sampleDir = '/Volumes/MacData/XDRemux/test-media/p0-2-verify';
    final oppoSample = File('$sampleDir/IMG20260807144352.heic');
    final liveStill = File('$sampleDir/IMG_3715.HEIC');
    final liveMovie = File('$sampleDir/IMG_3715.mov');

    test(
      'dual-layer HDR JPEG plan, convert, and verify succeed via FFI',
      () {
        final tmp = Directory.systemTemp.createTempSync('xdremux-dart-jpg-');
        try {
          final plan = XdRemuxFFI.planOutput(
            oppoSample.path,
            outputMode: 'oppo',
            outputContainer: 'jpeg',
            oppoCompatibility: 'on',
            oppoCameraTail: 'automatic',
          );
          expect(plan['success'], isTrue);
          expect(plan['convertible'], isTrue);
          expect(plan['output']['fileName'], 'IMG20260807144352_iso.jpg');
          expect(plan['output']['lossy'], isTrue);

          final outPath = '${tmp.path}/oppo_hdr.jpg';
          final report = XdRemuxFFI.convertPipeline(
            oppoSample.path,
            outPath,
            outputMode: 'oppo',
            outputContainer: 'jpeg',
            oppoCompatibility: 'on',
            oppoCameraTail: 'automatic',
          );
          expect(report['success'], isTrue, reason: '$report');
          expect(report['container'], 'jpeg');
          expect(report['lossy'], isTrue);
          expect(XdRemuxFFI.verifyHdrJpegOutput(outPath), isTrue);
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
      skip: !oppoSample.existsSync()
          ? 'needs local OPPO sample at $sampleDir'
          : null,
    );

    test(
      'Apple Live Photo discovery and Google HEIC/JPEG export succeed via FFI',
      () {
        final tmp = Directory.systemTemp.createTempSync('xdremux-dart-mp-');
        try {
          final discovered = XdRemuxFFI.discoverAppleLiveMovie(liveStill.path);
          expect(discovered['found'], isTrue, reason: '$discovered');
          expect(discovered['moviePath'], liveMovie.path);

          final paired = XdRemuxFFI.verifyAppleLivePair(
            liveStill.path,
            liveMovie.path,
          );
          expect(paired['paired'], isTrue, reason: '$paired');

          final heicOut = '${tmp.path}/IMG_3715_MP.heic';
          final heicRep = XdRemuxFFI.exportGoogleMotionPhoto(
            liveStill.path,
            liveMovie.path,
            heicOut,
            'google-heic',
          );
          expect(heicRep['success'], isTrue, reason: '$heicRep');
          expect(heicRep['container'], 'google-heic');
          expect(
            XdRemuxFFI.verifyGoogleMotionPhotoOutput(heicOut, 'google-heic'),
            isTrue,
          );

          final jpgOut = '${tmp.path}/IMG_3715_MP.jpg';
          final jpgRep = XdRemuxFFI.exportGoogleMotionPhoto(
            liveStill.path,
            liveMovie.path,
            jpgOut,
            'google-jpeg',
          );
          expect(jpgRep['success'], isTrue, reason: '$jpgRep');
          expect(jpgRep['container'], 'google-jpeg');
          expect(jpgRep['lossy'], isTrue);
          expect(
            XdRemuxFFI.verifyGoogleMotionPhotoOutput(jpgOut, 'google-jpeg'),
            isTrue,
          );
        } finally {
          tmp.deleteSync(recursive: true);
        }
      },
      skip: !(liveStill.existsSync() && liveMovie.existsSync())
          ? 'needs local Apple Live Photo pair at $sampleDir'
          : null,
    );
  });
}
