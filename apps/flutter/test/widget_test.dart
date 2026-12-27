import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/primitives/coloros_sidebar_item.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/apple_oppo_workflow_page.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/widgets/photo_library.dart';

void main() {
  setUpAll(() {
    // receive_sharing_intent's mobile implementation touches MethodChannels
    // unconditionally; stub it so widget tests run on the host without a
    // platform side.
    ReceiveSharingIntent.setMockValues(
      initialMedia: const [],
      mediaStream: const Stream.empty(),
    );
  });

  test(
    'input path filter accepts HEIC/HEIF/JPEG and rejects unrelated files',
    () {
      expect(isSupportedInputPath('photo.HEIC'), isTrue);
      expect(isSupportedInputPath('photo.heif'), isTrue);
      expect(isSupportedInputPath('photo.jpg'), isTrue);
      expect(isSupportedInputPath('photo.JPEG'), isTrue);
      expect(isSupportedInputPath('photo.png'), isFalse);
      expect(isSupportedInputPath('photo.txt'), isFalse);
    },
  );

  testWidgets('XdRemuxApp renders home page', (WidgetTester tester) async {
    await tester.pumpWidget(const XdRemuxApp());

    // App bar title is present
    expect(find.textContaining('XDRemux'), findsOneWidget);

    // Empty state shows "添加文件" button
    expect(find.widgetWithText(ColorOsButton, '添加文件'), findsOneWidget);

    expect(find.text('转换 HDR 照片'), findsOneWidget);
    expect(find.text('0/0'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets(
    'library sources open the intended picker and pause during intake',
    (tester) async {
      final calls = <String>[];
      Future<void> library(bool importing) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EmptyPhotoLibrary(
              onFiles: () => calls.add('files'),
              onPhotos: () => calls.add('photos'),
              importing: importing,
              desktop: false,
              message: '',
            ),
          ),
        ),
      );
      await library(false);
      await tester.tap(find.text('从相册选择'));
      await tester.tap(find.text('从文件选择'));
      expect(calls, ['photos', 'files']);
      await library(true);
      expect(
        tester
            .widget<ColorOsButton>(find.byKey(const Key('library-import')))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<ColorOsButton>(find.byKey(const Key('library-files')))
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets('AppBar no longer shows OPPO compat toggle', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());

    // The OPPO compat toggle was moved into the advanced settings section.
    expect(find.text('OPPO'), findsNothing);
  });

  testWidgets('Settings button opens bottom sheet', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());

    // Tap the settings (tune) icon button
    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();

    // Settings sheet should show its title and the sections that now exist.
    expect(find.text('默认转换设置'), findsOneWidget);
    expect(find.text('输出目标'), findsOneWidget);
    expect(find.text('ISO HDR JPEG'), findsOneWidget);
    expect(find.text('Apple 标准 HEIC'), findsOneWidget);
    // Apple-only controls stay hidden until the Apple HEIC target is chosen.
    expect(find.text('人像模式'), findsNothing);
    expect(find.text('跳过已有有效输出'), findsOneWidget);
    // The Swift "conversion engine" selector was retired (commit 6e6a184):
    // Apple platforms always convert through the packaged Rust core, so the
    // section must be gone everywhere, not only on Linux.
    expect(find.text('转换引擎'), findsNothing);
    expect(find.text('兼容性高级设置'), findsOneWidget);
    expect(find.text('一般保持默认；只在排查相册兼容性时修改'), findsOneWidget);
    await tester.tap(find.text('Apple 标准 HEIC'));
    await tester.pumpAndSettle();
    expect(find.text('人像模式'), findsOneWidget);

    expect(find.text('输入照片类型'), findsNothing);
    expect(find.text('OPPO 兼容模式'), findsNothing);

    await tester.ensureVisible(find.text('兼容性高级设置'));
    await tester.tap(find.text('兼容性高级设置'));
    await tester.pumpAndSettle();
    expect(find.text('输入照片类型'), findsOneWidget);
    expect(find.text('OPPO 兼容模式'), findsOneWidget);
    final x7 = find.byKey(const ValueKey(Family.x7));
    await tester.ensureVisible(x7);
    await tester.pumpAndSettle();
    await tester.tap(x7);
    await tester.pumpAndSettle();
    expect(tester.widget<ColorOsChip>(x7).selected, isTrue);
    expect(
      tester
          .widget<ColorOsChip>(find.byKey(const ValueKey(Family.auto)))
          .selected,
      isFalse,
    );
  });

  testWidgets(
    'macOS Apple writeback leaves restoration off until an original is chosen',
    (tester) async {
      await tester.pumpWidget(const XdRemuxApp());
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apple 标准 HEIC'));
      await tester.pumpAndSettle();
      final section = find.text('一帧影像，动用两台手机');
      await tester.ensureVisible(section);
      await tester.pumpAndSettle();
      await tester.tap(section);
      await tester.pumpAndSettle();
      final control = tester.widget<ColorOsSwitchRow>(
        find.widgetWithText(ColorOsSwitchRow, '按 OPPO 原始照片恢复可见原机水印'),
      );
      expect(control.value, isFalse);
      expect(control.onChanged, isNull);
      expect(find.text('选择 OPPO 原始照片后可恢复可见水印。'), findsOneWidget);
    },
    skip: !Platform.isMacOS,
  );

  testWidgets('Only Apple Standard HEIC shows editable photo features', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(375, 812);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const XdRemuxApp());
    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();

    Future<void> selectOutputTarget(String label) async {
      final field = find.byType(ColorOsDropdown<OutputTarget>);
      expect(field, findsOneWidget);
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    Future<void> toggle(String label) async {
      final tile = find.widgetWithText(ColorOsSwitchRow, label);
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    ColorOsSwitchRow tile(String label) => tester.widget<ColorOsSwitchRow>(
      find.widgetWithText(ColorOsSwitchRow, label),
    );

    // Apple-only editing controls are hidden while the inherited default is
    // an OPPO-compatible or JPEG output.
    expect(find.widgetWithText(ColorOsSwitchRow, '摄影风格 2'), findsNothing);
    expect(find.widgetWithText(ColorOsSwitchRow, '摄影风格 3'), findsNothing);
    expect(find.widgetWithText(ColorOsSwitchRow, '人像模式'), findsNothing);

    await selectOutputTarget('Apple 标准 HEIC');
    expect(find.textContaining('调整背景虚化强度'), findsOneWidget);
    await toggle('摄影风格 3');
    expect(tile('摄影风格 2').value, isTrue);
    expect(tile('摄影风格 2').onChanged, isNull);
    await toggle('人像模式');
    expect(tile('人像模式').value, isTrue);

    for (final target in ['OPPO 兼容 HEIC', 'ISO HDR JPEG']) {
      await selectOutputTarget(target);
      expect(find.widgetWithText(ColorOsSwitchRow, '摄影风格 2'), findsNothing);
      expect(find.widgetWithText(ColorOsSwitchRow, '摄影风格 3'), findsNothing);
      expect(find.widgetWithText(ColorOsSwitchRow, '人像模式'), findsNothing);
      await selectOutputTarget('Apple 标准 HEIC');
      expect(tile('摄影风格 2').value, isTrue);
      expect(tile('摄影风格 3').value, isTrue);
      expect(tile('人像模式').value, isTrue);
    }
  });

  testWidgets(
    'round trip places export and return side by side on a wide display',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: AppleOppoWorkflowPage()));
      await tester.pumpAndSettle();
      Rect step(int n) => tester.getRect(find.byKey(ValueKey('round-trip-$n')));
      expect(step(1).left, step(2).left);
      expect(step(1).right, lessThan(step(3).left));
      expect(step(1).top, step(3).top);
      expect(step(3).left, step(4).left);
      expect(
        tester
            .widget<ColorOsButton>(find.widgetWithText(ColorOsButton, '生成最终输出'))
            .onPressed,
        isNull,
      );
      tester.view.physicalSize = const Size(480, 1100);
      await tester.pumpAndSettle();
      expect(step(1).left, step(3).left);
      expect(step(3).top, greaterThan(step(2).bottom));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'wide settings retain changes across sections and a compact resize',
    (tester) async {
      const size = Size(1200, 820);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(() => setUiLanguage(AppLanguage.chinese));
      await tester.pumpWidget(const XdRemuxApp());
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      final dialog = find.byKey(const Key('settings-window'));
      final sidebar = find.byKey(const Key('settings-sidebar'));
      final language = find.byType(ColorOsDropdown<AppLanguage>);
      expect(dialog, findsOneWidget);
      expect(
        tester.getRect(sidebar).right,
        lessThan(tester.getRect(language).left),
      );
      expect(find.text('跳过已有有效输出'), findsNothing);
      Future<void> choose(String name) async {
        final row = find.byKey(Key('settings-$name'));
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(tester.widget<ColorOsSidebarItem>(row).selected, isTrue);
      }

      await tester.tap(language);
      await tester.pumpAndSettle();
      await tester.tap(find.text('English').last);
      await tester.pumpAndSettle();
      expect(find.text('Default conversion settings'), findsOneWidget);
      await choose('output');
      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), '_edited');
      await tester.pumpAndSettle();
      await choose('motion');
      expect(find.byType(ColorOsDropdown<MotionPhotoMode>), findsOneWidget);
      await choose('performance');
      expect(find.text('Max concurrency'), findsOneWidget);
      if (Platform.isMacOS) {
        await choose('roundTrip');
        expect(find.text('OPPO original photo'), findsOneWidget);
      }
      await choose('diagnostics');
      expect(find.text('Open source licenses'), findsOneWidget);
      await choose('output');
      expect(find.text('_edited'), findsOneWidget);
      tester.view.physicalSize = const Size(480, 760);
      await tester.pumpAndSettle();
      expect(sidebar, findsNothing);
      expect(language, findsOneWidget);
      expect(find.text('_edited'), findsOneWidget);
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ColorOsSidebarItem>(
              find.byKey(const Key('settings-output')),
            )
            .selected,
        isTrue,
      );
      expect(find.text('_edited'), findsOneWidget);
      await choose('general');
      await tester.tap(language);
      await tester.pumpAndSettle();
      await tester.tap(find.text('中文').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.all(excluding: {TargetPlatform.fuchsia}),
  );

  testWidgets(
    'desktop settings retain Portable and Android defaults after reopening',
    (tester) async {
      tester.view.physicalSize = const Size(1320, 880);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const XdRemuxApp());

      Future<void> press(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> choose(Finder picker, String label) async {
        await press(picker);
        await press(
          find.descendant(
            of: find.byKey(const Key('coloros-options')),
            matching: find.text(label),
          ),
        );
      }

      await press(find.byIcon(Icons.tune));
      final target = find.byType(ColorOsDropdown<OutputTarget>);
      if (tester.any(target)) {
        await choose(target, 'Apple 标准 HEIC');
      } else {
        await press(find.byKey(const ValueKey(OutputTarget.appleHeic)));
      }
      await press(find.widgetWithText(ColorOsSwitchRow, '摄影风格 3'));
      await choose(find.byKey(const Key('styles3-backend')), 'Portable');
      await choose(find.byKey(const Key('styles3-profile')), 'high-quality');
      final section = find.byKey(const Key('settings-motion'));
      await press(section);
      await choose(
        find.byType(ColorOsDropdown<MotionPhotoMode>),
        'Android 动态照片',
      );
      await choose(find.byType(ColorOsDropdown<AndroidMotionTarget>), '小米');
      await choose(find.byType(ColorOsDropdown<MotionFormat>), 'JPEG');
      expect(find.byType(Slider), findsOneWidget);
      await press(find.byTooltip('关闭'));
      await press(find.byIcon(Icons.tune));
      expect(find.text('high-quality'), findsOneWidget);
      await press(section);
      expect(find.text('小米'), findsOneWidget);
      expect(
        tester
            .widget<ColorOsDropdown<MotionFormat>>(
              find.byType(ColorOsDropdown<MotionFormat>),
            )
            .value,
        MotionFormat.jpeg,
      );
      expect(find.byType(Slider), findsOneWidget);
      await press(find.byTooltip('关闭'));
    },
  );

  testWidgets(
    'narrow settings keep both photo policies usable at large text sizes',
    (tester) async {
      tester.view.physicalSize = const Size(320, 812);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(() => setUiLanguage(AppLanguage.chinese));
      await tester.pumpWidget(const XdRemuxApp());
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final language = find.byType(ColorOsDropdown<AppLanguage>);
      await tester.tap(language);
      await tester.pumpAndSettle();
      await tester.tap(find.text('English').last);
      await tester.pumpAndSettle();
      expect(find.text('Default conversion settings'), findsOneWidget);

      Future<void> select<T extends Enum>(T value, String label) async {
        final picker = find.byType(ColorOsDropdown<T>);
        await tester.ensureVisible(picker);
        await tester.pumpAndSettle();
        expect(picker.hitTestable(), findsOneWidget);
        await tester.tap(picker);
        await tester.pumpAndSettle();
        final choice = find.text(label).last;
        await tester.ensureVisible(choice);
        await tester.pumpAndSettle();
        await tester.tap(choice);
        await tester.pumpAndSettle();
        expect(tester.widget<ColorOsDropdown<T>>(picker).value, value);
        expect(tester.takeException(), isNull);
      }

      await select(MotionPhotoMode.android, 'Android Motion Photo');
      await select(AndroidMotionTarget.xiaomi, 'Xiaomi');
      await select(AndroidMotionTarget.vivo, 'vivo');
      await select(AndroidMotionTarget.samsung, 'Samsung');
      await select(AndroidMotionTarget.huawei, 'Huawei');
      await select(AndroidMotionTarget.honor, 'HONOR');
      expect(
        find.textContaining('The native HONOR format is unavailable'),
        findsOneWidget,
      );
      await select(MotionFormat.jpeg, 'JPEG');
      final config = tester
          .state<HomePageState>(find.byType(HomePage))
          .conversionConfig;
      expect(config.androidMotion.target, AndroidMotionTarget.honor);
      expect(config.androidMotion.format, MotionFormat.jpeg);
      await select(MotionPhotoMode.stillAndVideo, 'Split still + video');
      expect(find.byType(ColorOsDropdown<MotionFormat>), findsNothing);
      const policy = AppleLivePhotoDefaultPolicy.googleHeic;
      await select(policy, policy.displayName);
    },
  );

  testWidgets('HDR JPEG target exposes adjustable primary quality', (
    tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());
    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('ISO HDR JPEG'));
    await tester.tap(find.text('ISO HDR JPEG'));
    await tester.pumpAndSettle();

    expect(find.text('主图质量'), findsOneWidget);
    final quality = find.byWidgetPredicate(
      (widget) => widget is Slider && widget.min == 50 && widget.max == 100,
    );
    expect(tester.widget<Slider>(quality).value, 95);
    await tester.ensureVisible(quality);
    await tester.tap(quality);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(quality).value, 75);
    await tester.tap(find.byIcon(Icons.close).hitTestable().last);
    await tester.pumpAndSettle();
    expect(quality, findsNothing);
    await tester.tap(find.byIcon(Icons.tune));
    await tester.pumpAndSettle();
    expect(quality, findsOneWidget);
    expect(tester.widget<Slider>(quality).value, 75);
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('Add files button is visible and enabled', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());

    // The empty-state button
    expect(find.widgetWithText(ColorOsButton, '添加文件'), findsOneWidget);

    final add = tester.widget<ColorOsButton>(
      find.byKey(const Key('library-import')),
    );
    expect(add.onPressed, isNotNull);
    expect(find.byKey(const Key('library-add')), findsNothing);
  });

  testWidgets('Apple/OPPO workflow has a desktop/Apple entry', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());

    expect(
      find.byIcon(Icons.auto_awesome_motion_outlined),
      (Platform.isMacOS ||
              Platform.isIOS ||
              Platform.isWindows ||
              Platform.isAndroid)
          ? findsOneWidget
          : findsNothing,
    );
  });

  testWidgets('Portrait lab is disabled on every platform', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const XdRemuxApp());

    expect(find.byIcon(Icons.camera_alt_outlined), findsNothing);
  });

  testWidgets(
    'empty mobile library offers import and puts secondary tools in More',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(const XdRemuxApp());

      expect(find.text('开始转换'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(
        find.byKey(const Key('library-import')).hitTestable(),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.auto_awesome_motion_outlined), findsNothing);
      expect(find.byType(GridView), findsNothing);
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      if (Platform.isMacOS || Platform.isWindows) {
        expect(find.text('一帧影像，动用两台手机'), findsOneWidget);
      }
      expect(find.text('清空队列'), findsNothing);
    },
  );

  test(
    'Motion Photo policy defaults to livePhotoPair and persists in config',
    () {
      final config = ConversionConfig();
      expect(config.motionPhotoDefaultMode, MotionPhotoMode.livePhotoPair);

      // JSON round-trip preserves a non-default choice.
      config.motionPhotoDefaultMode = MotionPhotoMode.still;
      final restored = ConversionConfig.fromJson(config.toJson());
      expect(restored.motionPhotoDefaultMode, MotionPhotoMode.still);

      // Unknown persisted values (e.g. legacy 'skip') fall back to livePhotoPair.
      final legacy = ConversionConfig.fromJson(
        config.toJson()..['motionPhotoDefaultMode'] = 'skip',
      );
      expect(legacy.motionPhotoDefaultMode, MotionPhotoMode.livePhotoPair);

      // QueueItem defaults to livePhotoPair as well.
      final item = QueueItem(
        id: 't',
        inputPath: '/a.jpg',
        outputPath: '/b.heic',
      );
      expect(item.motionPhotoMode, MotionPhotoMode.livePhotoPair);
      expect(item.motionPhoto, isNull);
    },
  );

  test('MotionPhotoSummary labels', () {
    const summary = MotionPhotoSummary(
      kind: 'oppoLivePhoto',
      stillBytes: 4 * 1024 * 1024,
      videoBytes: 8 * 1024 * 1024,
      streamCount: 2,
    );
    expect(summary.isDualStream, isTrue);
    expect(summary.videoSizeLabel, '8.0MB');
    const single = MotionPhotoSummary(
      kind: 'androidMotionPhotoV1',
      stillBytes: 1024,
      videoBytes: 512 * 1024,
      streamCount: 1,
    );
    expect(single.isDualStream, isFalse);
    expect(single.videoSizeLabel, '512KB');
  });

  test(
    'findOriginalDonorForConvertedFile resolves converted output to donor',
    () {
      final tempDir = Directory.systemTemp.createTempSync('xdremux_donor_test');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final donorFile = File(
        '${tempDir.path}${Platform.pathSeparator}IMG_0001.heic',
      );
      donorFile.writeAsBytesSync([1, 2, 3]);

      final convertedFile = File(
        '${tempDir.path}${Platform.pathSeparator}IMG_0001_iso.heic',
      );
      convertedFile.writeAsBytesSync([4, 5, 6]);

      final resolved = findOriginalDonorForConvertedFile(convertedFile.path);
      expect(resolved, equals(donorFile.path));

      final nonExistentDonorFile = File(
        '${tempDir.path}${Platform.pathSeparator}IMG_9999_iso.heic',
      );
      nonExistentDonorFile.writeAsBytesSync([7, 8, 9]);
      expect(
        findOriginalDonorForConvertedFile(nonExistentDonorFile.path),
        isNull,
      );

      final customDonor = File(
        '${tempDir.path}${Platform.pathSeparator}IMG_0002.jpg',
      );
      customDonor.writeAsBytesSync([1, 2, 3]);
      final customConverted = File(
        '${tempDir.path}${Platform.pathSeparator}IMG_0002_custom.heic',
      );
      customConverted.writeAsBytesSync([4, 5, 6]);
      expect(
        findOriginalDonorForConvertedFile(
          customConverted.path,
          customSuffix: '_custom',
        ),
        equals(customDonor.path),
      );
    },
  );
}
