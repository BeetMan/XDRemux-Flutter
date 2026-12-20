import 'dart:io';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/transfer/transfer_live_photo.dart';
import 'package:xdremux/services/transfer/transfer_models.dart';

/// Non-text payloads so extraction must preserve every byte, not just text.
final _stillBytes = List<int>.generate(32 * 1024, (i) => (i * 29 + 17) & 0xff);
final _movieBytes = List<int>.generate(48 * 1024, (i) => (i * 53 + 11) & 0xff);

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('live-zip-'));
  tearDown(() => temp.deleteSync(recursive: true));

  test('a zipped .pvt unpacks into the same bundle', () async {
    final pvt = Directory('${temp.path}/IMG_1.pvt')..createSync();
    File('${pvt.path}/IMG_1.heic').writeAsBytesSync(_stillBytes);
    File('${pvt.path}/IMG_1.mov').writeAsBytesSync(_movieBytes);
    File('${pvt.path}/metadata.plist').writeAsStringSync('plist');
    File('${pvt.path}/.DS_Store').writeAsBytesSync([0xde, 0xad, 0xbe, 0xef]);
    final zip = await zipLivePhotoBundle(pvt.path);
    expect(isLivePhotoZip(zip), isTrue);
    final out = Directory('${temp.path}/out')..createSync();
    final parts = await extractLivePhotoZip(zip, out.path, 'IMG_1.pvt.zip');
    expect(parts.bundle, '${out.path}${Platform.pathSeparator}IMG_1.pvt');
    expect(File(parts.still).readAsBytesSync(), _stillBytes);
    expect(File(parts.movie).readAsBytesSync(), _movieBytes);
    expect(File('${parts.bundle}/metadata.plist').existsSync(), isTrue);
    expect(File('${parts.bundle}/.DS_Store').existsSync(), isFalse);
    await expectLater(
      extractLivePhotoZip(zip, out.path, 'IMG_1.pvt.zip'),
      throwsA(
        isA<TransferException>().having(
          (e) => e.code,
          'code',
          'already_exists',
        ),
      ),
    );
  });

  test(
    'queue materialization uses member sizes and writes just the pair',
    () async {
      final pvt = Directory('${temp.path}/Queue.pvt')..createSync();
      File('${pvt.path}/Queue.heic').writeAsBytesSync(_stillBytes);
      File('${pvt.path}/other-name.mov').writeAsBytesSync(_movieBytes);
      File('${pvt.path}/metadata.plist').writeAsStringSync('metadata');
      final zip = await zipLivePhotoBundle(pvt.path);
      addTearDown(() => File(zip).parent.delete(recursive: true));
      expect(
        await livePhotoQueueBytes(zip, 'Queue.pvt.zip'),
        _stillBytes.length + _movieBytes.length,
      );
      final stage = Directory('${temp.path}/stage')..createSync();
      final result = await extractLivePhotoQueueInputs(
        zip,
        stage.path,
        'Queue.pvt.zip',
      );
      expect(await File(result.still).readAsBytes(), _stillBytes);
      expect(await File(result.movie).readAsBytes(), _movieBytes);
      expect(
        stage.listSync().map((file) => file.uri.pathSegments.last),
        unorderedEquals(['Queue.heic', 'other-name.mov']),
      );
    },
  );

  test('the preview still comes out of a received zip', () async {
    final pvt = Directory('${temp.path}/IMG_2.pvt')..createSync();
    File('${pvt.path}/IMG_2.heic').writeAsBytesSync(_stillBytes);
    File('${pvt.path}/IMG_2.mov').writeAsBytesSync(_movieBytes);
    final zip = await zipLivePhotoBundle(pvt.path);
    final out = Directory('${temp.path}/preview')..createSync();
    final still = await extractLivePhotoStill(zip, out.path);
    expect(File(still).uri.pathSegments.last, 'IMG_2.heic');
    expect(File(still).readAsBytesSync(), _stillBytes);
    final emitted = out.listSync();
    expect(emitted, hasLength(1));
    expect(emitted.single, isA<File>());
    expect(File(still).existsSync(), isTrue);
  });

  for (final stillOnly in [true, false]) {
    test(
      'a bundle missing ${stillOnly ? 'its MOV' : 'its still'} leaves no residue',
      () async {
        final pvt = Directory('${temp.path}/IMG_3.pvt')..createSync();
        if (stillOnly) {
          File('${pvt.path}/IMG_3.heic').writeAsBytesSync(_stillBytes);
        } else {
          File('${pvt.path}/IMG_3.mov').writeAsBytesSync(_movieBytes);
        }
        final zip = await zipLivePhotoBundle(pvt.path);
        final out = Directory('${temp.path}/out')..createSync();
        await expectLater(
          extractLivePhotoZip(zip, out.path, 'IMG_3.pvt.zip'),
          throwsA(
            isA<TransferException>().having(
              (e) => e.code,
              'code',
              'invalid_live_photo',
            ),
          ),
        );
        expect(Directory('${out.path}/IMG_3.pvt').existsSync(), isFalse);
        expect(out.listSync(), isEmpty);
      },
    );
  }

  test('a zip without a matching still is rejected during preview', () async {
    final pvt = Directory('${temp.path}/IMG_4.pvt')..createSync();
    File('${pvt.path}/IMG_4.mov').writeAsBytesSync(_movieBytes);
    final zip = await zipLivePhotoBundle(pvt.path);
    final out = Directory('${temp.path}/preview')..createSync();
    await expectLater(
      extractLivePhotoStill(zip, out.path),
      throwsA(
        isA<TransferException>().having(
          (e) => e.code,
          'code',
          'invalid_live_photo',
        ),
      ),
    );
    expect(out.listSync(), isEmpty);
  });

  for (final entry in [
    '../evil.heic',
    'IMG_1.pvt/../evil.mov',
    'other/x.mov',
    'IMG_1.pvt/nested/IMG_1.heic',
    'IMG_1.pvt/.hidden.heic',
  ]) {
    test('rejects an entry outside the bundle: $entry', () async {
      final archive = Archive()
        ..add(ArchiveFile.bytes('IMG_1.pvt/IMG_1.heic', [1]))
        ..add(ArchiveFile.bytes('IMG_1.pvt/IMG_1.mov', [1]))
        ..add(ArchiveFile.bytes(entry, [1]));
      final zip = File('${temp.path}/IMG_1.pvt.zip')
        ..writeAsBytesSync(ZipEncoder().encode(archive));
      await expectLater(
        extractLivePhotoZip(zip.path, temp.path, 'IMG_1.pvt.zip'),
        throwsA(
          isA<TransferException>().having(
            (e) => e.code,
            'code',
            'invalid_live_photo',
          ),
        ),
      );
      expect(Directory('${temp.path}/IMG_1.pvt').existsSync(), isFalse);
    });
  }
}
