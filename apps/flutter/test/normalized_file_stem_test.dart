import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/main.dart';

void main() {
  test('Android cache prefixes do not break Live Photo stem pairing', () {
    const still =
        '/data/user/0/io.github.beetman.xdremux/cache/picked_files/1797758988645767_IMG_3715.HEIC';
    const movie =
        '/data/user/0/io.github.beetman.xdremux/cache/picked_files/1797758988605907_IMG_3715.mov';
    expect(normalizedFileStem(still), 'img_3715');
    expect(normalizedFileStem(movie), 'img_3715');
    expect(normalizedFileStem(still), normalizedFileStem(movie));
  });

  test('plain Live Photo names keep their original stem', () {
    expect(normalizedFileStem('/tmp/IMG_3715.HEIC'), 'img_3715');
    expect(normalizedFileStem(r'C:\photos\IMG_3715.mov'), 'img_3715');
  });

  test('a real numeric filename is not stripped unless it uses the cache prefix', () {
    expect(normalizedFileStem('/tmp/20261220.heic'), '20261220');
    expect(normalizedFileStem('/tmp/123_photo.heic'), '123_photo');
  });
}
