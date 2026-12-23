import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/organize_page.dart';
import 'package:xdremux/services/background_ffi.dart';

class _OutputPicker extends FilePickerPlatform {
  _OutputPicker(this.output);
  final String output;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => output;
}

void main() {
  late Directory dir;
  File file(String name) => File('${dir.path}/$name');
  File write(String name, String data) {
    final f = file(name)..createSync(recursive: true);
    f.writeAsStringSync(data);
    return f;
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('xdremux-organize-');
    OrganizePage.inputDirectoryPickerForTesting = () async => dir.path;
  });
  tearDown(() {
    OrganizePage.inputDirectoryPickerForTesting = null;
    BackgroundFfi.resetForTesting();
    dir.deleteSync(recursive: true);
  });

  Future<void> waitFor(WidgetTester tester, String text) async {
    for (var i = 0; i < 500 && !tester.any(find.textContaining(text)); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(find.textContaining(text), findsOneWidget);
  }

  Future<void> scan(WidgetTester tester, int photos, int live) async {
    tester.view.physicalSize = const Size(1280, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: OrganizePage()));
    await tester.tap(find.text('选择照片目录'));
    await waitFor(tester, '$live 组实况照片');
    expect(find.textContaining('共 $photos 张照片'), findsOneWidget);
  }

  Future<void> copy(
    WidgetTester tester,
    int copied,
    int skipped,
    int failed,
  ) async {
    await tester.tap(find.text('开始整理'));
    await tester.pump();
    await waitFor(tester, '$copied 张已复制，$skipped 张跳过，$failed 张失败');
  }

  testWidgets(
    'scan skips packages and unrelated files, copy protects a newly occupied still',
    (tester) async {
      write('A.HEIC', 'original');
      write('B.jpg', 'second');
      write('README', 'notes');
      write('x.PVT/inside.HEIC', 'in bundle');
      write('静态照片/previous.jpg', 'previous');
      await scan(tester, 3, 0);
      final old = write('静态照片/A.HEIC', 'KEEP');
      await copy(tester, 1, 1, 1);
      expect(old.readAsStringSync(), 'KEEP');
      expect(file('静态照片/B.jpg').readAsStringSync(), 'second');
      old.deleteSync();
      await copy(tester, 1, 2, 0);
      expect(old.readAsStringSync(), 'original');
      expect(file('静态照片/inside.HEIC').existsSync(), isFalse);
      expect(file('A.HEIC').readAsStringSync(), 'original');
    },
  );

  testWidgets('selecting nested output excludes its prior contents', (
    tester,
  ) async {
    write('input.jpg', 'input');
    write('out/old.jpg', 'KEEP');
    await scan(tester, 2, 0);
    final picker = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = picker);
    FilePickerPlatform.instance = _OutputPicker(
      file('out').path + Platform.pathSeparator,
    );
    await tester.tap(find.byIcon(Icons.output));
    await waitFor(tester, '共 1 张照片');
    await copy(tester, 1, 0, 0);
    expect(file('out/old.jpg').readAsStringSync(), 'KEEP');
    expect(file('out/静态照片/input.jpg').readAsStringSync(), 'input');
    expect(file('out/静态照片/old.jpg').existsSync(), isFalse);
  });

  testWidgets('an original already in its mode directory is skipped', (
    tester,
  ) async {
    final src = write('静态照片/A.jpg', 'original');
    OrganizePage.inputDirectoryPickerForTesting = () async => src.parent.path;
    await scan(tester, 1, 0);
    final picker = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = picker);
    FilePickerPlatform.instance = _OutputPicker(
      dir.path + Platform.pathSeparator,
    );
    await tester.tap(find.byIcon(Icons.output));
    await tester.pump();
    await waitFor(tester, '共 1 张照片');
    await copy(tester, 0, 1, 0);
    expect(src.readAsStringSync(), 'original');
    expect(src.parent.listSync(), hasLength(1));
  });

  testWidgets(
    'switching output and rescanning keep only the selected originals',
    (tester) async {
      write('Still Photos/trip/a.jpg', 'a');
      write('实况照片/trip/b.jpg', 'b');
      await scan(tester, 2, 0);
      await copy(tester, 2, 0, 0);

      final export = Directory(file('export').path)..createSync();
      final picker = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = picker);
      FilePickerPlatform.instance = _OutputPicker(export.path);
      await tester.tap(find.byIcon(Icons.output));
      await tester.pump();
      await waitFor(tester, '共 2 张照片');
      await copy(tester, 2, 0, 0);
      expect(Directory(file('export/静态照片').path).listSync(), hasLength(2));

      write('c.jpg', 'c');
      await tester.tap(find.text('选择照片目录'));
      await tester.pump();
      await waitFor(tester, '共 3 张照片');
      await copy(tester, 3, 0, 0);
      expect(file('export/静态照片/c.jpg').readAsStringSync(), 'c');
      expect(file('静态照片/c.jpg').existsSync(), isFalse);
    },
  );

  testWidgets('missing input leaves no reserved destination', (tester) async {
    final src = write('gone.jpg', 'data');
    await scan(tester, 1, 0);
    src.deleteSync();
    await copy(tester, 0, 0, 1);
    expect(file('静态照片/gone.jpg').existsSync(), isFalse);
  });

  final media =
      Platform.environment['XDREMUX_MEDIA_ROOT'] ?? '../../../test-media';
  final a = '$media/sources/iphone-18-pro-live/IMG_0004/IMG_0004';
  final b = '$media/sources/iphone-live-3715/IMG_3715';
  final available = [
    '$a.HEIC',
    '$a.MOV',
    '$b.HEIC',
    '$b.mov',
  ].every((s) => File(s).existsSync());
  void add(String source, String name) {
    file(name).parent.createSync(recursive: true);
    File(source).copySync(file(name).path);
  }

  final bundle = Directory('$media/p0-2-verify/out/IMG_3715_iso.pvt');
  testWidgets('a real Live Photo bundle remains intact', (tester) async {
    final files = bundle.listSync().whereType<File>();
    for (final f in files) {
      add(f.path, 'copy.pvt/${f.uri.pathSegments.last}');
    }
    write('loose.jpg', 'loose');
    await scan(tester, 1, 0);
    await copy(tester, 1, 0, 0);
    for (final f in files) {
      final copy = file('copy.pvt/${f.uri.pathSegments.last}');
      expect(listEquals(copy.readAsBytesSync(), f.readAsBytesSync()), isTrue);
    }
  }, skip: !bundle.existsSync());

  testWidgets('a pre-existing Live Photos folder can supply a matching MOV', (
    tester,
  ) async {
    add('$a.HEIC', 'X.HEIC');
    add('$a.MOV', 'Live Photos/X.MOV');
    add('$b.HEIC', 'Live Photos/Y.HEIC');
    add('$b.mov', 'Live Photos/Y.mov');
    await scan(tester, 2, 2);
    await copy(tester, 2, 0, 0);
    expect(file('实况照片/X.mov').existsSync(), isTrue);
    expect(file('实况照片/Y.mov').existsSync(), isTrue);
  }, skip: !available);

  testWidgets(
    'same-name Live Photos in two folders keep both originals and matching MOVs',
    (tester) async {
      add('$a.HEIC', 'one/A.HEIC');
      add('$a.MOV', 'one/A.MOV');
      add('$b.HEIC', 'two/A.HEIC');
      add('$b.mov', 'two/A.mov');
      add('$b.HEIC', 'wrong.HEIC');
      add('$a.MOV', 'wrong.MOV');
      final old = write('实况照片/A.mov', 'KEEP');
      write('实况照片/A (2).HEIC', 'OTHER');
      await scan(tester, 4, 2);
      expect(find.textContaining('A (3).HEIC + A (3).mov'), findsOneWidget);
      await copy(tester, 4, 0, 0);
      expect(old.readAsStringSync(), 'KEEP');
      expect(file('实况照片/A (2).HEIC').readAsStringSync(), 'OTHER');
      final sizes = <int>{};
      for (var i in [3, 4]) {
        final still = file('实况照片/A ($i).HEIC');
        final video = file('实况照片/A ($i).mov');
        expect(XdRemuxFFI.livePhotoPairValid(still.path, video.path), isTrue);
        final isFirst = video.lengthSync() == File('$a.MOV').lengthSync();
        final originalVideo = File(isFirst ? '$a.MOV' : '$b.mov');
        final originalStill = File(isFirst ? '$a.HEIC' : '$b.HEIC');
        expect(
          listEquals(still.readAsBytesSync(), originalStill.readAsBytesSync()),
          isTrue,
        );
        expect(
          listEquals(video.readAsBytesSync(), originalVideo.readAsBytesSync()),
          isTrue,
        );
        sizes.add(video.lengthSync());
      }
      expect(sizes, {File('$a.MOV').lengthSync(), File('$b.mov').lengthSync()});
      expect(file('静态照片/wrong.HEIC').existsSync(), isTrue);
      expect(file('静态照片/wrong.mov').existsSync(), isFalse);
      await copy(tester, 0, 4, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      // The new session can see the originals and four in-place assets.
      await scan(tester, 8, 4);
      expect(find.byIcon(Icons.skip_next), findsNWidgets(4));
    },
    skip: !available,
  );

  testWidgets(
    'late still or MOV conflict keeps both old targets and rolls back the other half',
    (tester) async {
      add('$a.HEIC', 'X.HEIC');
      add('$a.MOV', 'X.MOV');
      add('$b.HEIC', 'Y.HEIC');
      add('$b.mov', 'Y.mov');
      await scan(tester, 2, 2);
      final kept = write('实况照片/X.HEIC', 'KEEP');
      final blocked = Directory(file('实况照片/Y.mov').path)..createSync();
      await copy(tester, 0, 0, 2);
      expect(kept.readAsStringSync(), 'KEEP');
      expect(blocked.existsSync(), isTrue);
      expect(file('实况照片/X.mov').existsSync(), isFalse);
      expect(file('实况照片/Y.HEIC').existsSync(), isFalse);
      kept.deleteSync();
      blocked.deleteSync();
      await copy(tester, 2, 0, 0);
      for (final name in ['X', 'Y']) {
        expect(
          XdRemuxFFI.livePhotoPairValid(
            file('实况照片/$name.HEIC').path,
            file('实况照片/$name.mov').path,
          ),
          isTrue,
        );
      }
    },
    skip: !available,
  );
}
