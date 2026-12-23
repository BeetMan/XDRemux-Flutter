import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/motion_photo_service.dart';
import 'package:xdremux/services/output_export_service.dart';

class _Destination implements OutputExportDestination {
  @override
  final String operatingSystem;
  final calls = <String>[];
  final saved = <String>[];
  List<String>? shared;
  bool? originals;
  _Destination(this.operatingSystem);
  @override
  Future<bool> galleryPermission() async => true;
  @override
  Future<void> saveImage(String path, String? album) async {
    calls.add('image');
    saved.add(path);
  }

  @override
  Future<void> saveVideo(String path, String? album) async {
    calls.add('video');
    saved.add(path);
  }

  @override
  Future<void> saveLivePhoto(String still, String movie) async {
    calls.add('live');
    saved.addAll([still, movie]);
  }

  @override
  Future<void> share(List<String> paths, {required bool originals}) async {
    calls.add('share');
    shared = List.of(paths);
    this.originals = originals;
  }
}

/// Host tests can only reach the Rust core when the tester and the library
/// share an architecture (the macOS darwin-x64 tester cannot open an arm64
/// core). Skip the real-file test rather than fail on such hosts.
final bool _coreLoadable = () {
  try {
    XdRemuxFFI.version();
    return true;
  } catch (_) {
    return false;
  }
}();

const _plist =
    '<?xml version="1.0" encoding="UTF-8"?>\n'
    '<plist version="1.0"><dict><key>PFVideoComplementMetadataVersionKey</key>'
    '<string>1</string></dict></plist>\n';

/// Non-text payloads so the ZIP round trip cannot pass through UTF-8 decoding.
final _stillBytes = List<int>.unmodifiable(
  List<int>.generate(32 * 1024, (i) => (i * 29 + 17) & 0xff),
);
final _movieBytes = List<int>.unmodifiable(
  List<int>.generate(48 * 1024, (i) => (i * 53 + 11) & 0xff),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bundle paths', () {
    test('POSIX bundle paths round-trip', () {
      const flat = '/out/IMG_1_iso.heic';
      const bundled = '/out/IMG_1_iso.pvt/IMG_1_iso.heic';
      expect(livePhotoBundledPath(flat), bundled);
      expect(livePhotoBundleDir(bundled), '/out/IMG_1_iso.pvt');
      expect(livePhotoFlatPath(bundled), flat);
      expect(livePhotoMoviePath(bundled), '/out/IMG_1_iso.pvt/IMG_1_iso.mov');
      expect(livePhotoBundleDir(flat), isNull);
      expect(livePhotoFlatPath(flat), flat);
    });

    test('Windows separators are kept when bundling', () {
      expect(
        livePhotoBundledPath(r'C:\out\实况 1x_iso.heic'),
        r'C:\out\实况 1x_iso.pvt\实况 1x_iso.heic',
      );
    });
  });

  test('bundling setting defaults on and persists', () {
    final config = ConversionConfig();
    expect(config.livePhotoBundle, isTrue);
    config.livePhotoBundle = false;
    expect(ConversionConfig.fromJson(config.toJson()).livePhotoBundle, isFalse);
    expect(config.copy().livePhotoBundle, isFalse);
    // Settings saved before the option existed (0.4.5) get the new default.
    final legacy = config.toJson()..remove('livePhotoBundle');
    expect(ConversionConfig.fromJson(legacy).livePhotoBundle, isTrue);
  });

  group('export of a .pvt item', () {
    late Directory temp;
    late QueueItem item;
    late String bundle;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('xdremux-pvt-test-');
      bundle = '${temp.path}/out.pvt';
      await Directory(bundle).create();
      await File('$bundle/out.heic').writeAsBytes(_stillBytes);
      await File('$bundle/out.mov').writeAsBytes(_movieBytes);
      await File('$bundle/metadata.plist').writeAsString(_plist);
      item = QueueItem(
        id: 'pvt',
        inputPath: '${temp.path}/source.jpg',
        outputPath: '$bundle/out.heic',
        status: QueueItemStatus.converted,
        motionPhoto: const MotionPhotoSummary(
          kind: 'oppoLivePhoto',
          stillBytes: 1,
          videoBytes: 1,
          streamCount: 2,
        ),
      );
    });
    tearDown(() => temp.delete(recursive: true));

    test('LAN transfer sends the whole bundle, not just the still', () async {
      expect(outputTransferPaths(item), [bundle]);
      final loose = QueueItem(
        id: 'loose',
        inputPath: item.inputPath,
        outputPath: '${temp.path}/flat.heic',
        status: QueueItemStatus.converted,
        motionPhoto: item.motionPhoto,
      );
      await File('${temp.path}/flat.heic').writeAsString('still');
      await File('${temp.path}/flat.mov').writeAsString('movie');
      expect(outputTransferPaths(loose), [
        '${temp.path}/flat.heic',
        '${temp.path}/flat.mov',
      ]);
    });

    OutputExportService service(
      _Destination destination, {
      List<String>? archived,
      LivePhotoBundleValidator? validateBundle,
    }) => OutputExportService(
      destination: destination,
      validatePair: (_, _) async => true,
      validateBundle:
          validateBundle ??
          (dir) async => File('$dir/metadata.plist').existsSync(),
      archiveBundle: (dir) async {
        archived?.add(dir);
        return '${temp.path}/out.pvt.zip';
      },
    );

    for (final os in ['android', 'windows', 'linux', 'ohos']) {
      test('$os share sends one zip of the bundle', () async {
        final destination = _Destination(os);
        final archived = <String>[];
        await service(destination, archived: archived).share(item);
        expect(archived, [bundle]);
        expect(destination.shared, ['${temp.path}/out.pvt.zip']);
        expect(destination.originals, isTrue);
      });
    }

    for (final os in ['ios', 'macos']) {
      test('$os share sends the .pvt directory itself', () async {
        final destination = _Destination(os);
        final archived = <String>[];
        await service(destination, archived: archived).share(item);
        expect(archived, isEmpty);
        expect(destination.shared, [bundle]);
        expect(destination.originals, isTrue);
      });
    }

    test('Android saves the inner HEIF + MOV', () async {
      final destination = _Destination('android');
      final result = await service(destination).save(item);
      expect(result.success, isTrue);
      expect(destination.saved, ['$bundle/out.heic', '$bundle/out.mov']);
    });

    test('iOS saves the inner pair as one Live Photo', () async {
      final destination = _Destination('ios');
      final result = await service(destination).save(item);
      expect(result.kind, GalleryExportKind.livePhoto);
      expect(destination.calls, ['live']);
      expect(destination.saved, ['$bundle/out.heic', '$bundle/out.mov']);
    });

    test('a bundle without metadata.plist is refused', () async {
      await File('$bundle/metadata.plist').delete();
      final destination = _Destination('android');
      final result = await service(destination).save(item);
      expect(result.success, isFalse);
      expect(result.errorMessage, contains('metadata.plist'));
      expect(destination.calls, isEmpty);
      await expectLater(service(destination).share(item), throwsStateError);
      expect(destination.shared, isNull);
    });

    test('failed whole-bundle check refuses share and gallery save even when pair passes', () async {
      for (final os in ['ios', 'android', 'windows']) {
        final destination = _Destination(os);
        final svc = service(destination, validateBundle: (_) async => false);
        await expectLater(svc.share(item), throwsStateError);
        expect(destination.shared, isNull);
        expect(destination.calls, isEmpty);
        final saved = await svc.save(item);
        expect(saved.success, isFalse);
        expect(saved.errorMessage, contains('metadata.plist'));
        expect(
          saved.errorMessage,
          anyOf(contains('请重新转换'), contains('convert again')),
        );
        expect(destination.saved, isEmpty);
        expect(destination.calls, isEmpty);
      }
    });

    test('loose pairs and single _MP.jpg never call whole-bundle validator', () async {
      final looseStill = '${temp.path}/loose_iso.heic';
      await File(looseStill).writeAsBytes(_stillBytes);
      await File('${temp.path}/loose_iso.mov').writeAsBytes(_movieBytes);
      final loose = QueueItem(
        id: 'loose-no-bundle',
        inputPath: looseStill,
        outputPath: looseStill,
        status: QueueItemStatus.converted,
        motionPhoto: const MotionPhotoSummary(
          kind: 'appleLivePhoto',
          stillBytes: 1,
          videoBytes: 1,
          streamCount: 2,
        ),
      );
      final mp = '${temp.path}/motion_MP.jpg';
      await File(mp).writeAsBytes(_stillBytes);
      final mpItem = QueueItem(
        id: 'mp-single',
        inputPath: mp,
        outputPath: mp,
        status: QueueItemStatus.converted,
      );
      var bundleCalls = 0;
      final dest = _Destination('ios');
      final svc = OutputExportService(
        destination: dest,
        validatePair: (_, _) async => true,
        validateBundle: (_) async {
          bundleCalls++;
          return false;
        },
        archiveBundle: (b) async => '$b.zip',
      );
      await svc.share(loose);
      expect(dest.shared, [looseStill, '${temp.path}/loose_iso.mov']);
      final mpSave = await svc.save(mpItem);
      expect(mpSave.success, isTrue);
      expect(bundleCalls, 0);
    });

    test('each export checks the current bundle once, including its pair', () async {
      var bundleCalls = 0;
      var pairCalls = 0;
      final dest = _Destination('ios');
      final svc = OutputExportService(
        destination: dest,
        validatePair: (_, _) async {
          pairCalls++;
          return true;
        },
        validateBundle: (dir) async {
          bundleCalls++;
          return !await File('$dir/second.mov').exists();
        },
      );
      await svc.share(item);
      expect(bundleCalls, 1);
      final extra = await File('$bundle/second.mov').writeAsBytes(_movieBytes);
      expect((await svc.save(item)).success, isFalse);
      await expectLater(svc.share(item), throwsStateError);
      expect(dest.calls, ['share']);
      await extra.delete();
      expect((await svc.save(item)).success, isTrue);
      expect(dest.calls, ['share', 'live']);
      expect(bundleCalls, 4);
      expect(pairCalls, 0);
    });

    group('real FFI metadata.plist XML v1 and export gates', () {
      const sampleDir = '../../../test-media/p0-2-verify';
      final sampleBundle = File(
        '$sampleDir/out/IMG_3715_iso.pvt/metadata.plist',
      ).absolute.parent;

      test('C-FFI bundle_valid rejects all corrupt plist variants without auto-repair', () {
        if (!_coreLoadable || !File('${sampleBundle.path}/metadata.plist').existsSync()) {
          markTestSkipped('core dylib or sample PVT unavailable');
          return;
        }
        final orig = File('${sampleBundle.path}/metadata.plist').readAsBytesSync();
        final xml = utf8.decode(orig);
        final cutEnd = xml.indexOf('</key>') + '</key>'.length;
        final entry = '<key>PFVideoComplementMetadataVersionKey</key><string>1</string>';
        final cases = <String, List<int>>{
          'truncated': utf8.encode(xml.substring(0, cutEnd)),
          'version2': utf8.encode(xml.replaceAll('<string>1</string>', '<string>2</string>')),
          'wrong-type-int': utf8.encode(xml.replaceAll('<string>1</string>', '<integer>1</integer>')),
          'wrong-type-bool': utf8.encode(xml.replaceAll('<string>1</string>', '<true/>')),
          'missing-key': utf8.encode('<plist version="1.0"><dict><key>Other</key><string>1</string></dict></plist>'),
          'duplicate': utf8.encode(xml.replaceAll('</dict>', '$entry</dict>')),
          'nested-only': utf8.encode('<plist version="1.0"><dict><key>Outer</key><dict>$entry</dict></dict></plist>'),
          'nested-also-present': utf8.encode(xml.replaceAll('</dict>', '<key>Outer</key><dict>$entry</dict></dict>')),
          'comment-only': utf8.encode('<plist version="1.0"><dict><!-- $entry --></dict></plist>'),
          'concatenated': utf8.encode('$xml$xml'),
          'truncated-plist-end': utf8.encode(xml.replaceAll('</plist>', '')),
        };
        final root = Directory('${temp.path}/u1_ffi_matrix')..createSync();
        var i = 0;
        for (final e in cases.entries) {
          final dir = Directory('${root.path}/${i++}.pvt')..createSync();
          for (final name in ['IMG_3715_iso.heic', 'IMG_3715_iso.mov']) {
            File('${sampleBundle.path}/$name').copySync('${dir.path}/$name');
          }
          final plistFile = File('${dir.path}/metadata.plist')..writeAsBytesSync(e.value);
          final still = '${dir.path}/IMG_3715_iso.heic';
          final mov = '${dir.path}/IMG_3715_iso.mov';
          expect(XdRemuxFFI.livePhotoPairValid(still, mov), isTrue, reason: '${e.key}: pair still matches');
          expect(XdRemuxFFI.livePhotoBundleValid(dir.path), isFalse, reason: '${e.key}: bundle rejected');
          expect(plistFile.readAsBytesSync(), e.value, reason: '${e.key}: bytes untouched');
        }

        // Positive XML cases: extra legal keys + comment decoy alongside valid key.
        final posDir = Directory('${root.path}/positive.pvt')..createSync();
        for (final name in ['IMG_3715_iso.heic', 'IMG_3715_iso.mov']) {
          File('${sampleBundle.path}/$name').copySync('${posDir.path}/$name');
        }
        final posXml = xml.replaceAll(
          '<dict>',
          '<dict><!-- <key>PFVideoComplementMetadataVersionKey</key><string>2</string> -->',
        ).replaceAll(
          '</dict>',
          '<key>ExtraKey</key><dict><key>Sub</key><integer>9</integer></dict></dict>',
        );
        File('${posDir.path}/metadata.plist').writeAsStringSync(posXml);
        expect(XdRemuxFFI.livePhotoBundleValid(posDir.path), isTrue);
      });

      test('OutputExportService default validator blocks corrupt bundle share/save via real FFI', () async {
        if (!_coreLoadable || !File('${sampleBundle.path}/metadata.plist').existsSync()) {
          markTestSkipped('core dylib or sample PVT unavailable');
          return;
        }
        final dir = Directory('${temp.path}/u1_export_real.pvt')..createSync();
        for (final name in ['IMG_3715_iso.heic', 'IMG_3715_iso.mov']) {
          File('${sampleBundle.path}/$name').copySync('${dir.path}/$name');
        }
        final plistFile = File('${dir.path}/metadata.plist')
          ..writeAsBytesSync(File('${sampleBundle.path}/metadata.plist').readAsBytesSync());
        final still = '${dir.path}/IMG_3715_iso.heic';
        final mov = '${dir.path}/IMG_3715_iso.mov';
        final item = QueueItem(
          id: 'real-pvt',
          inputPath: still,
          outputPath: still,
          status: QueueItemStatus.converted,
          publishedOutputPaths: [still, mov],
          motionPhoto: const MotionPhotoSummary(
            kind: 'appleLivePhoto',
            stillBytes: 1,
            videoBytes: 1,
            streamCount: 2,
          ),
        );

        // Valid bundle passes share and gallery save with no injected validator.
        final okDest = _Destination('ios');
        final okSvc = OutputExportService(destination: okDest);
        await okSvc.share(item);
        expect(okDest.shared, [dir.path]);
        final extra = await File(mov).copy('${dir.path}/second.mov');
        expect((await okSvc.save(item)).success, isFalse);
        await expectLater(okSvc.share(item), throwsStateError);
        expect(okDest.calls, ['share']);
        await extra.delete();
        final okSave = await okSvc.save(item);
        expect(okSave.success, isTrue);
        expect(okDest.calls, ['share', 'live']);

        // Corrupt plist version 2 while HEIC/MOV remain valid: both blocked.
        final badBytes = utf8.encode(
          utf8.decode(plistFile.readAsBytesSync()).replaceAll('<string>1</string>', '<string>2</string>'),
        );
        plistFile.writeAsBytesSync(badBytes);
        for (final os in ['ios', 'android']) {
          final d = _Destination(os);
          final svc = OutputExportService(destination: d);
          await expectLater(svc.share(item), throwsStateError);
          expect(d.shared, isNull);
          final res = await svc.save(item);
          expect(res.success, isFalse);
          expect(res.errorMessage, contains('metadata.plist'));
          expect(d.calls, isEmpty);
          expect(d.saved, isEmpty);
        }
        expect(plistFile.readAsBytesSync(), badBytes);
      });
    });

    test(
      'zip keeps the <name>.pvt/ prefix, skips hidden files, stores bytes',
      () async {
        await File('$bundle/.DS_Store').writeAsString('finder');
        final zip = await zipLivePhotoBundle(bundle);
        expect(zip, endsWith('out.pvt.zip'));
        final archive = ZipDecoder().decodeBytes(await File(zip).readAsBytes());
        final names =
            archive.files.where((f) => f.isFile).map((f) => f.name).toList()
              ..sort();
        expect(names, [
          'out.pvt/metadata.plist',
          'out.pvt/out.heic',
          'out.pvt/out.mov',
        ]);
        final heic = archive.files.firstWhere(
          (f) => f.name == 'out.pvt/out.heic',
        );
        expect(heic.content, _stillBytes);
        final mov = archive.files.firstWhere(
          (f) => f.name == 'out.pvt/out.mov',
        );
        expect(mov.content, _movieBytes);
        final metadata = archive.files.firstWhere(
          (f) => f.name == 'out.pvt/metadata.plist',
        );
        expect(utf8.decode(metadata.content), _plist);
        await File(zip).parent.delete(recursive: true);
      },
    );
  });

  const sample =
      '/Volumes/MacData/XDRemux/test-media/sources/oppo-motion-photos/标准 1x.jpg';
  test(
    'real OPPO conversion composes a valid .pvt and retries in place',
    () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (_) async => Directory.systemTemp.path,
          );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final temp = await Directory.systemTemp.createTemp('xdremux-pvt-e2e-');
      addTearDown(() => temp.delete(recursive: true));
      final before = sha256.convert(await File(sample).readAsBytes());
      final flat = '${temp.path}/标准 1x_iso.heic';
      for (var attempt = 0; attempt < 2; attempt++) {
        final converted = XdRemuxFFI.convert(sample, flat);
        final ok = converted.success;
        final error = converted.errorMessage.toDartStringOrNull();
        XdRemuxFFI.freeResult(converted);
        expect(ok, isTrue, reason: error);
        final still = await MotionPhotoService.composeLivePhoto(
          sample,
          flat,
          bundle: true,
        );
        expect(still, livePhotoBundledPath(flat));
        expect(
          XdRemuxFFI.livePhotoBundleValid(livePhotoBundleDir(still)!),
          isTrue,
        );
        expect(File(flat).existsSync(), isFalse, reason: 'loose still removed');
        expect(File(livePhotoMoviePath(flat)).existsSync(), isFalse);
        final entries = temp.listSync().map(
          (e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last,
        );
        expect(entries, ['标准 1x_iso.pvt'], reason: 'no staging leftovers');
      }
      final item = QueueItem(
        id: 'real',
        inputPath: sample,
        outputPath: livePhotoBundledPath(flat),
        status: QueueItemStatus.converted,
        motionPhoto: const MotionPhotoSummary(
          kind: 'oppoLivePhoto',
          stillBytes: 1,
          videoBytes: 1,
          streamCount: 2,
        ),
      );
      // Default validator: the actual Rust pair check.
      final files = await OutputExportService(
        destination: _Destination('android'),
      ).filesFor(item);
      expect(files, [item.outputPath, livePhotoMoviePath(item.outputPath)]);
      expect(sha256.convert(await File(sample).readAsBytes()), before);
    },
    skip: !File(sample).existsSync()
        ? 'Local OPPO motion sample unavailable'
        : !_coreLoadable
        ? 'Rust core not loadable by this flutter_tester'
        : false,
  );
}
