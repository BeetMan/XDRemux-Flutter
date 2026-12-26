import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/widgets/photo_conversion_options.dart';
import 'package:xdremux/widgets/queue_photo_thumbnail.dart';

class _Profile extends PathProviderPlatform {
  final String root;
  _Profile(this.root);

  @override
  Future<String> getApplicationSupportPath() async => root;
  @override
  Future<String> getTemporaryPath() async => root;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const fixture = String.fromEnvironment('STORE_SAMPLE');
  const images = String.fromEnvironment('STORE_IMAGES');
  testWidgets('Inspect and split the public motion photo', (tester) async {
    final root = Directory.systemTemp.createTempSync('Photos-');
    final input = File(fixture).copySync('${root.path}/motion1.jpg');
    final profile = Directory('${root.path}/profile')..createSync();
    PathProviderPlatform.instance = _Profile(profile.path);
    SharedPreferences.setMockInitialValues({'language': 'english'});
    final boundary = GlobalKey();
    await binding.setSurfaceSize(const Size(1600, 1000));
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: const XdRemuxApp()),
    );

    HomePageState home() => tester.state<HomePageState>(find.byType(HomePage));
    Future<void> until(bool Function() ready, String why) async {
      for (var i = 0; i < 300; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pump();
        if (ready()) return;
      }
      fail(why);
    }

    Future<void> capture(String name) async {
      if (images.isEmpty) return;
      await tester.pumpAndSettle();
      final layer =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final frame = await layer.toImage();
        expect(frame.width, 1600);
        expect(frame.height, 1000);
        final data = await frame.toByteData(format: ui.ImageByteFormat.png);
        frame.dispose();
        File('$images/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
      });
    }

    await until(
      () => tester.any(find.textContaining('XDRemux')) && home().canEditQueue,
      'App did not start',
    );
    await tester.pumpAndSettle();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      'xdremux/drop',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onFilesDropped', [input.path]),
      ),
      (_) {},
    );
    await until(
      () =>
          home().queueItems.length == 1 &&
          home().canEditQueue &&
          !home().queueItems.single.admissionCheckInProgress,
      'Import did not finish',
    );
    final item = home().queueItems.single;
    expect(item.motionPhoto, isNotNull);
    bool thumbnailReady({required bool converted}) {
      final image = find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is QueuePhotoThumbnail && w.isConverted == converted,
        ),
        matching: find.byType(RawImage),
      );
      return tester.widgetList<RawImage>(image).any((w) => w.image != null);
    }

    await until(
      () => thumbnailReady(converted: false),
      'Missing input thumbnail',
    );
    await capture('input');
    await tester.tap(find.text('motion1.jpg').last);
    final resolution = find.text('3072 × 4608 (14.2 MP)');
    await until(
      () =>
          tester.any(find.byType(PhotoMotionModeField)) &&
          !tester.any(find.byKey(const Key('photo-details-metadata-pending'))),
      'Photo details did not load',
    );
    await tester.pumpAndSettle();
    await capture('options');

    final menu = find.descendant(
      of: find.byType(PhotoMotionModeField),
      matching: find.byType(DropdownButtonFormField<String>),
    );
    final scroll = Scrollable.of(tester.element(menu));
    final pane = find.byWidget(scroll.widget);
    await tester.scrollUntilVisible(resolution, 300, scrollable: pane);
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(tester.element(resolution), alignment: 0.45);
    await capture('details');
    scroll.position.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.ensureVisible(menu);
    await tester.pumpAndSettle();
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Split still and video').last);
    await tester.pumpAndSettle();
    expect(item.motionPhotoModeOverride, MotionPhotoMode.stillAndVideo);
    await tester.tap(find.text('Convert this photo'));
    await until(() => item.status.isTerminal, 'Conversion did not finish');
    expect(item.isSuccessful, isTrue, reason: item.errorMessage);
    final still = File('${root.path}/motion1_iso.heic');
    final movie = File('${root.path}/motion1_iso.motion.mp4');
    expect(XdRemuxFFI.verifyOutput(still.path), isTrue);
    expect(movie.lengthSync(), greaterThan(0));
    expect(
      listEquals(input.readAsBytesSync(), File(fixture).readAsBytesSync()),
      isTrue,
    );
    debugPrint(
      'XDRemux ${XdRemuxFFI.version()}: 3072 x 4608, HEIC ${still.lengthSync()} bytes, MP4 ${movie.lengthSync()} bytes',
    );
    final cache = QueuePhotoThumbnail.cache;
    await until(
      () =>
          thumbnailReady(converted: true) ||
          (cache.containsKey(item.outputPath) &&
              cache[item.outputPath] == null),
      'Output thumbnail request did not finish',
    );
    debugPrint('HEIC thumbnail rendered: ${thumbnailReady(converted: true)}');
    await Scrollable.ensureVisible(
      tester.element(find.text('Result')),
      alignment: 0.06,
    );
    await capture('result');
    await tester.tap(
      find
          .descendant(
            of: find.byType(PhotoDetailsSession),
            matching: find.byIcon(Icons.close),
          )
          .first,
    );
    await until(
      () => !tester.any(find.byType(SnackBar)),
      'Notification stayed open',
    );
    await capture('queue');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    root.deleteSync(recursive: true);
  }, skip: fixture.isEmpty);
}
