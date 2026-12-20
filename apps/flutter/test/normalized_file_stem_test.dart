import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/main.dart';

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
