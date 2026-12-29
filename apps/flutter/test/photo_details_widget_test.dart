import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ui/material/frosted_surface.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_chip.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/ui/primitives/coloros_switch.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/file_action_service.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/widgets/photo_details_content.dart';
import 'package:xdremux/widgets/photo_output_summary.dart';
import 'package:xdremux/widgets/queue_photo_thumbnail.dart';

class FakePhotoDetailsHost implements PhotoDetailsHost {
  FakePhotoDetailsHost(this.item, this.config, {required this.fallbackDir}) {
    rebuildPlan();
  }

  @override
  final ValueNotifier<int> queueRevision = ValueNotifier<int>(0);

  final QueueItem item;
  @override
  List<QueueItem> get queueItems => [item];
  final ConversionConfig config;
  final String fallbackDir;
  PhotoItemPlan? plan;
  bool editable = true;
  final convertedIds = <String>[];
  final reconvertedIds = <String>[];
  final cancelledIds = <String>[];
  final sharedIds = <String>[];
  final savedIds = <String>[];
  final outputActionIds = <String>[];
  final sentOriginalIds = <String>[];
  final removedIds = <String>[];

  void rebuildPlan() {
    plan = buildPhotoQueuePlanSnapshot(
      [item],
      config,
      fallbackDir: fallbackDir,
    ).byItemId[item.id];
  }

  void notify() {
    rebuildPlan();
    queueRevision.value++;
  }

  @override
  QueueItem? queueItemById(String itemId) => itemId == item.id ? item : null;

  @override
  PhotoItemPlan? photoExecutionPlanForItem(String itemId) =>
      itemId == item.id ? plan : null;

  @override
  bool get canEditQueue => editable;

  @override
  bool updatePhotoOptionsForItem(
    String itemId,
    PhotoOptions Function(PhotoOptions options) update,
  ) {
    if (!editable || itemId != item.id) return false;
    item.updatePhotoOptions(config, update);
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool resetPhotoSettingsForItem(String itemId) {
    if (!editable || itemId != item.id || !item.hasCustomPhotoSettings) {
      return false;
    }
    item.resetPhotoSettings();
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool setAppleLivePhotoModeForItem(String itemId, AppleLivePhotoMode mode) {
    if (!editable || itemId != item.id) return false;
    item.overrideAppleLivePhotoMode(mode);
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool clearAppleLivePhotoModeOverrideForItem(String itemId) {
    if (!editable || itemId != item.id) return false;
    item.clearAppleLivePhotoModeOverride();
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool followOutputTargetForAppleLivePhotoItem(String itemId) {
    if (!editable || itemId != item.id) return false;
    item.followOutputTargetForAppleLivePhoto();
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool setMotionPhotoModeForItem(String itemId, MotionPhotoMode mode) {
    if (!editable || itemId != item.id) return false;
    item.overrideMotionPhotoMode(mode);
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool setAndroidMotionOptionsForItem(
    String itemId,
    AndroidMotionOptions options,
  ) {
    if (!editable || itemId != item.id) return false;
    item.overrideMotionPhotoMode(
      MotionPhotoMode.android,
      androidMotion: options,
    );
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  bool clearMotionPhotoModeOverrideForItem(String itemId) {
    if (!editable || itemId != item.id) return false;
    item.clearMotionPhotoModeOverride();
    item.markTerminalForRedo();
    notify();
    return true;
  }

  @override
  Future<void> convertQueueItem(String itemId) async {
    convertedIds.add(itemId);
  }

  @override
  Future<void> reconvertQueueItem(String itemId) async {
    reconvertedIds.add(itemId);
  }

  @override
  bool canCancelSingleItemRound(String itemId) => itemId == item.id;

  @override
  void cancelSingleItemRound(String itemId) => cancelledIds.add(itemId);

  @override
  void showOutputActionsForItem(QueueItem item) => outputActionIds.add(item.id);

  @override
  bool get canSendOriginal => true;

  @override
  Future<void> sendOriginalForItem(QueueItem item) async {
    sentOriginalIds.add(item.id);
  }

  @override
  void removeQueueItem(String itemId) => removedIds.add(itemId);

  @override
  Future<void> saveOutputForItem(QueueItem item) async => savedIds.add(item.id);

  @override
  Future<void> shareOutputForItem(QueueItem item) async {
    sharedIds.add(item.id);
  }

  @override
  void revealOutputForItem(QueueItem item) {}

  @override
  Future<void> openOutputForItem(QueueItem item) async {}

  @override
  bool get showsMobileGallerySave => true;

  @override
  bool get photoPlanRefreshInProgress => false;
}

ConversionConfig detailsConfig(OutputTarget target) {
  final config = ConversionConfig(
    jpegQuality: 95,
    outputDirectory: 'out',
    appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.auto,
  );
  config.outputTarget = target;
  return config;
}

QueueItem detailsItem(
  Directory temp, {
  String id = 'photo',
  bool appleLivePair = false,
  bool embeddedMotion = false,
}) {
  final input = File('${temp.path}/$id.heic')
    ..writeAsBytesSync(const [1, 2, 3]);
  return QueueItem(
    id: id,
    inputPath: input.path,
    outputPath: '${temp.path}/out/$id.heic',
    appleLiveMoviePath: appleLivePair ? '${temp.path}/$id.mov' : null,
    motionPhoto: embeddedMotion
        ? const MotionPhotoSummary(
            kind: 'androidMotionPhotoV1',
            stillBytes: 100,
            videoBytes: 200,
            streamCount: 1,
          )
        : null,
  );
}

const detailsMetadata = PhotoDetailsModel(success: true);

Future<void> pumpDetails(
  WidgetTester tester,
  FakePhotoDetailsHost host, {
  Size size = const Size(1024, 800),
  double textScale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: PhotoDetailsSession(
            itemId: host.item.id,
            host: host,
            details: detailsMetadata,
            fileSizeMb: '1.00',
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  if (host.item.status == QueueItemStatus.running) {
    await tester.pump(const Duration(milliseconds: 100));
  } else {
    await tester.pumpAndSettle();
  }
}

Future<void> chooseDropdownItem(
  WidgetTester tester,
  Finder dropdown,
  String label,
) async {
  await tester.ensureVisible(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(dropdown);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> tapOutputTarget(WidgetTester tester, OutputTarget target) async {
  final choices = find.byKey(const Key('photo-output-targets'));
  if (tester.any(choices)) {
    await tester.ensureVisible(choices);
    await tester.pumpAndSettle();
    final choice = find.byKey(ValueKey(target));
    expect(tester.widget<ColorOsChip>(choice).onPressed, isNotNull);
    await tester.tap(choice);
    await tester.pumpAndSettle();
    return;
  }
  final dropdown = find.byType(ColorOsDropdown<OutputTarget>);
  final label = switch (target) {
    OutputTarget.oppoHeic => 'OPPO 兼容 HEIC',
    OutputTarget.appleHeic => 'Apple 标准 HEIC',
    OutputTarget.hdrJpeg => 'ISO HDR JPEG',
  };
  await chooseDropdownItem(tester, dropdown, label);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('xdremux-details-widget-');
  });
  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  testWidgets('details switch between side-by-side and vertical arrangements', (
    tester,
  ) async {
    final item = detailsItem(temp);
    final config = detailsConfig(OutputTarget.oppoHeic)
      ..outputDirectory = '${temp.path}/out';
    final host = FakePhotoDetailsHost(
      item,
      config,
      fallbackDir: '${temp.path}/out',
    );
    await pumpDetails(tester, host, size: const Size(1024, 800));
    final widePreview = tester.getTopLeft(find.byType(QueuePhotoThumbnail));
    final wideControls = tester.getTopLeft(find.text('本次输出'));
    expect(wideControls.dx, greaterThan(widePreview.dx + 180));

    tester.view.physicalSize = const Size(480, 800);
    await tester.pumpAndSettle();
    final narrowPreview = tester.getTopLeft(find.byType(QueuePhotoThumbnail));
    final narrowControls = tester.getTopLeft(find.text('本次输出'));
    expect(narrowControls.dx, lessThan(narrowPreview.dx + 80));
    expect(narrowControls.dy, greaterThan(narrowPreview.dy + 180));

    tester.view.physicalSize = const Size(1024, 800);
    await tester.pumpAndSettle();
    final restoredControls = tester.getTopLeft(find.text('本次输出'));
    expect(restoredControls.dx, greaterThan(widePreview.dx + 180));
  });

  testWidgets(
    'landscape details give the photo full height beside the safe action',
    (tester) async {
      final host = FakePhotoDetailsHost(
        detailsItem(temp),
        detailsConfig(OutputTarget.oppoHeic),
        fallbackDir: temp.path,
      );
      const size = Size(872, 393);
      tester.view.padding = const FakeViewPadding(left: 49, top: 24, right: 48);
      tester.view.viewPadding = tester.view.padding;
      await pumpDetails(tester, host, size: size);
      final photo = find.byKey(const Key('photo-preview-open'));
      final action = find.text('转换这张');
      final rect = tester.getRect(photo);
      expect(rect.height, greaterThan(240));
      expect(rect.left, greaterThanOrEqualTo(49));
      expect(tester.getRect(action).left, greaterThan(rect.right));
      expect(tester.getRect(action).right, lessThan(size.width - 48));
      expect(tester.getBottomLeft(action).dy, lessThan(size.height));
      expect(find.byType(BackButton).hitTestable(), findsOneWidget);
      await pumpDetails(tester, host, size: size, textScale: 2);
      expect(action.hitTestable(), findsOneWidget);
      expect(
        tester.getTopLeft(action).dy,
        greaterThan(tester.getTopLeft(photo).dy),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'narrow details fill the screen and keep file info behind a disclosure',
    (tester) async {
      final item = detailsItem(temp);
      final config = detailsConfig(OutputTarget.oppoHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
      tester.view.viewPadding = tester.view.padding;
      await pumpDetails(tester, host, size: const Size(390, 844));
      final surface = find.byKey(const Key('photo-details-surface'));
      expect(tester.getRect(surface), const Rect.fromLTWH(0, 0, 390, 844));
      final back = find.byType(BackButton);
      expect(back.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(back).dy, greaterThanOrEqualTo(44));
      expect(
        tester.getCenter(find.text(item.fileName).first).dy,
        closeTo(tester.getCenter(back).dy, 1),
      );
      final preview = find.byType(QueuePhotoThumbnail);
      expect(tester.widget<QueuePhotoThumbnail>(preview).fit, BoxFit.contain);
      expect(tester.getBottomLeft(find.text('转换选项')).dy, lessThan(844 - 100));
      expect(find.text(item.inputPath), findsNothing);
      final info = find.text('照片信息与路径');
      final list = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(info, 250, scrollable: list);
      await tester.tap(info);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(item.inputPath),
        300,
        scrollable: list,
      );
      await tester.pumpAndSettle();
      expect(find.text(item.inputPath).hitTestable(), findsOneWidget);
      final convert = find.text('转换这张');
      expect(convert.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(convert).dy, lessThan(844 - 34));
      expect(back.hitTestable(), findsOneWidget);

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = call.arguments['text'] as String;
          }
          return null;
        },
      );
      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(FrostedSurface),
          matching: find.text('复制全部信息'),
        ),
      );
      await tester.pumpAndSettle();
      expect(copied, contains(item.inputPath));
      expect(copied, contains(item.outputPath));
      expect(find.byType(SnackBar), findsOneWidget);
      expect(
        tester.getBottomLeft(find.byType(SnackBar)).dy,
        lessThanOrEqualTo(tester.getTopLeft(convert).dy),
      );
      expect(convert.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('details explain a blocked request once, before conversion', (
    tester,
  ) async {
    const reason = '当前模型目录没有「high-quality」档位。';
    final item = detailsItem(temp)
      ..status = QueueItemStatus.failed
      ..admissionIssue = const PhotoAdmissionIssue(
        PhotoAdmissionIssueKind.requestUnsupported,
        reason,
      )
      ..errorMessage = reason;
    final host = FakePhotoDetailsHost(
      item,
      detailsConfig(OutputTarget.appleHeic),
      fallbackDir: temp.path,
    );
    await pumpDetails(tester, host, size: const Size(390, 844));
    expect(find.text('无法转换这张照片'), findsOneWidget);
    expect(find.text(reason), findsOneWidget);
    expect(find.text('上次转换失败'), findsNothing);
  });

  testWidgets('narrow details put errors and result actions before settings', (
    tester,
  ) async {
    final item = detailsItem(temp)
      ..status = QueueItemStatus.failed
      ..errorMessage = 'unavailable';
    final host = FakePhotoDetailsHost(
      item,
      detailsConfig(OutputTarget.oppoHeic),
      fallbackDir: temp.path,
    );
    await pumpDetails(tester, host, size: const Size(390, 844));
    expect(
      tester.getTopLeft(find.text('上次转换失败')).dy,
      lessThan(tester.getTopLeft(find.text('转换选项')).dy),
    );
    expect(find.text('重试').hitTestable(), findsOneWidget);
    File(item.outputPath)
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([1, 2]);
    item.status = QueueItemStatus.converted;
    item.publishedOutputPaths.add(item.outputPath);
    host.notify();
    await tester.pumpAndSettle();
    expect(find.text('上次转换失败'), findsNothing);
    final save = find.widgetWithText(ColorOsButton, '保存');
    expect(save.hitTestable(), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(host.savedIds, [item.id]);
    final more = find.widgetWithText(ColorOsButton, '更多');
    await tester.ensureVisible(more);
    await tester.pumpAndSettle();
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(host.outputActionIds, [item.id]);
    expect(
      tester.getTopLeft(find.text('成品')).dy,
      lessThan(tester.getTopLeft(find.text('实际结果')).dy),
    );
    expect(
      tester.getTopLeft(find.text('实际结果')).dy,
      lessThan(tester.getTopLeft(find.text('转换选项')).dy),
    );
  });

  testWidgets('200 percent text keeps the wide window vertically scrollable', (
    tester,
  ) async {
    final item = detailsItem(temp);
    final config = detailsConfig(OutputTarget.oppoHeic)
      ..outputDirectory = '${temp.path}/out';
    final host = FakePhotoDetailsHost(
      item,
      config,
      fallbackDir: '${temp.path}/out',
    );
    await pumpDetails(tester, host, size: const Size(1024, 900), textScale: 2);
    final preview = tester.getTopLeft(find.byType(QueuePhotoThumbnail));
    await tester.scrollUntilVisible(
      find.text('本次输出'),
      160,
      scrollable: find
          .ancestor(
            of: find.byType(QueuePhotoThumbnail),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final controls = tester.getTopLeft(find.text('本次输出'));
    expect(controls.dx, lessThan(preview.dx + 80));
    expect(controls.dy, greaterThan(preview.dy));
  });

  testWidgets(
    'custom badge and summary fade on edit and reset, not on refresh',
    (tester) async {
      final item = detailsItem(temp);
      final host = FakePhotoDetailsHost(
        item,
        detailsConfig(OutputTarget.appleHeic),
        fallbackDir: temp.path,
      );
      await pumpDetails(tester, host, size: const Size(1200, 920));

      final picker = find.byKey(const Key('photo-output-targets'));
      final badge = find.text('自定义');
      final reset = find.text('恢复默认');
      double opacity(Finder text) => tester
          .widget<FadeTransition>(
            find
                .ancestor(of: text, matching: find.byType(FadeTransition))
                .first,
          )
          .opacity
          .value;
      // The x265 gain-map control can push the summary just outside the
      // viewport. Its cached transition must still track edits and resets.
      double summaryOpacity() => opacity(
        find
            .descendant(
              of: find.byType(PhotoOutputSummary, skipOffstage: false),
              matching: find.byType(Text, skipOffstage: false),
              skipOffstage: false,
            )
            .first,
      );

      final position = tester.getTopLeft(picker);
      expect(summaryOpacity(), 1);
      expect(host.queueRevision.value, 0);
      await tester.tap(
        find.descendant(of: picker, matching: find.text('ISO HDR JPEG')),
      );
      await tester.pump();
      expect(host.queueRevision.value, 1);
      expect(tester.getTopLeft(picker), position);
      expect(item.hasCustomPhotoSettings, isTrue);
      expect(reset.hitTestable(), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 65));
      expect(opacity(badge), inExclusiveRange(0, 1));
      expect(summaryOpacity(), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(opacity(badge), 1);
      expect(summaryOpacity(), 1);

      host.notify();
      await tester.pump();
      expect(opacity(badge), 1);
      expect(summaryOpacity(), 1);
      await tester.tap(reset);
      await tester.pump();
      expect(host.queueRevision.value, 3);
      expect(item.hasCustomPhotoSettings, isFalse);
      expect(reset, findsNothing);
      expect(badge, findsNothing);
      await tester.pump(const Duration(milliseconds: 65));
      expect(summaryOpacity(), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(summaryOpacity(), 1);
      expect(tester.getTopLeft(picker), position);
      expect(host.queueRevision.value, 3);
      expect(item.redoPending, isFalse);
    },
  );

  testWidgets(
    'custom edits are independent, hidden Apple preferences survive, and reset restores inheritance',
    (tester) async {
      final item = detailsItem(temp, appleLivePair: true);
      final config = detailsConfig(OutputTarget.appleHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      await pumpDetails(tester, host);

      expect(find.text('自定义'), findsNothing);
      await tapOutputTarget(tester, OutputTarget.hdrJpeg);
      expect(item.photoOptions?.outputTarget, OutputTarget.hdrJpeg);
      expect(find.text('自定义'), findsOneWidget);
      expect(find.widgetWithText(ColorOsSwitchRow, '摄影风格 3'), findsNothing);

      await tapOutputTarget(tester, OutputTarget.appleHeic);
      final styles3 = find.widgetWithText(ColorOsSwitchRow, '摄影风格 3');
      await tester.ensureVisible(styles3);
      await tester.tap(styles3);
      await tester.pumpAndSettle();
      expect(item.photoOptions?.applePhotographicStyles3, isTrue);
      final styles2 = tester.widget<ColorOsSwitchRow>(
        find.widgetWithText(ColorOsSwitchRow, '摄影风格 2'),
      );
      expect(styles2.onChanged, isNull);

      final liveDropdown = find.byType(ColorOsDropdown<String>);
      await chooseDropdownItem(tester, liveDropdown.first, '跟随输出目标');
      expect(
        item.appleLivePhotoModeOverride,
        AppleLivePhotoModeSelection.followOutputTarget,
      );

      final reset = find.text('恢复默认');
      await tester.ensureVisible(reset);
      await tester.pumpAndSettle();
      await tester.tap(reset);
      await tester.pumpAndSettle();
      expect(item.photoOptions, isNull);
      expect(item.appleLivePhotoModeOverride, isNull);
      expect(item.hasCustomPhotoSettings, isFalse);
      expect(find.text('自定义'), findsNothing);
    },
  );

  testWidgets(
    'Android motion fields edit the embedded policy and restore inheritance',
    (tester) async {
      final item = detailsItem(temp, embeddedMotion: true);
      final config = detailsConfig(OutputTarget.appleHeic)
        ..applePhotographicStyles3 = true
        ..androidMotion = const AndroidMotionOptions(
          target: AndroidMotionTarget.oppo,
        );
      final host = FakePhotoDetailsHost(item, config, fallbackDir: temp.path);
      await pumpDetails(tester, host, size: const Size(390, 844));
      await chooseDropdownItem(
        tester,
        find.byType(ColorOsDropdown<String>).first,
        'Android 动态照片',
      );
      expect(host.plan!.resolution.exportsAndroidMotionPhoto, isTrue);
      expect(find.text('摄影风格 3'), findsNothing);
      expect(find.byKey(const Key('photo-output-targets')), findsNothing);
      expect(item.photoOptions, isNull);
      await chooseDropdownItem(
        tester,
        find.byType(ColorOsDropdown<AndroidMotionTarget>),
        'vivo',
      );
      expect(item.androidMotionOverride?.target, AndroidMotionTarget.vivo);
      expect(find.textContaining('vivo 动态 JPEG 原样保留'), findsOneWidget);
      await chooseDropdownItem(
        tester,
        find.byType(ColorOsDropdown<AndroidMotionTarget>),
        '小米',
      );
      await chooseDropdownItem(
        tester,
        find.byType(ColorOsDropdown<MotionFormat>),
        'JPEG',
      );
      expect(find.textContaining('有可用增益图时转为双层 HDR JPEG'), findsOneWidget);
      expect(find.textContaining('仅支持 HEIC 原片'), findsNothing);
      expect(item.androidMotionOverride?.target, AndroidMotionTarget.xiaomi);
      expect(item.androidMotionOverride?.format, MotionFormat.jpeg);
      expect(config.androidMotion.target, AndroidMotionTarget.oppo);
      expect(config.androidMotion.format, MotionFormat.source);
      await chooseDropdownItem(
        tester,
        find.byType(ColorOsDropdown<String>).first,
        '使用默认（Live Photo 合成）',
      );
      expect(item.hasCustomPhotoSettings, isFalse);
      expect(item.androidMotionOverride, isNull);
      expect(find.byType(ColorOsDropdown<MotionFormat>), findsNothing);
      expect(find.text('摄影风格 3'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'split Motion Photo mode is preserved across JPEG degradation and restored on HEIC',
    (tester) async {
      final item = detailsItem(temp, embeddedMotion: true);
      final config = detailsConfig(OutputTarget.oppoHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      await pumpDetails(tester, host);

      final motionDropdown = find.byType(ColorOsDropdown<String>);
      await chooseDropdownItem(tester, motionDropdown.first, '合成 Apple 实况');
      expect(item.motionPhotoModeOverride, MotionPhotoMode.livePhotoPair);

      await tapOutputTarget(tester, OutputTarget.hdrJpeg);
      expect(item.motionPhotoModeOverride, MotionPhotoMode.livePhotoPair);
      expect(
        host.plan?.resolution.effectiveMotionPhotoMode,
        MotionPhotoMode.still,
      );
      expect(find.textContaining('编辑选择：合成 Apple 实况'), findsOneWidget);

      await chooseDropdownItem(tester, motionDropdown.first, '拆分静帧和视频');
      expect(item.motionPhotoModeOverride, MotionPhotoMode.stillAndVideo);
      expect(
        host.plan?.resolution.effectiveMotionPhotoMode,
        MotionPhotoMode.stillAndVideo,
      );
      expect(find.textContaining('JPEG + 视频'), findsWidgets);

      await tapOutputTarget(tester, OutputTarget.oppoHeic);
      expect(
        host.plan?.resolution.effectiveMotionPhotoMode,
        MotionPhotoMode.stillAndVideo,
      );
      expect(find.textContaining('HEIC + 视频'), findsWidgets);
    },
  );

  testWidgets(
    'primary quality commits once and is only offered for JPEG output',
    (tester) async {
      final item = detailsItem(temp);
      final config = detailsConfig(OutputTarget.oppoHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      await pumpDetails(tester, host);
      expect(find.byType(Slider), findsNothing);

      await tapOutputTarget(tester, OutputTarget.hdrJpeg);
      final slider = find.byType(Slider);
      expect(slider, findsOneWidget);
      await tester.ensureVisible(slider);
      await tester.tap(slider);
      await tester.pumpAndSettle();
      expect(item.photoOptions?.jpegQuality, isNotNull);
      expect(item.photoOptions?.jpegQuality, isNot(95));
    },
  );

  testWidgets(
    'editing a completed photo shows a clear redo state and keeps previous result actions',
    (tester) async {
      final item = detailsItem(temp);
      final config = detailsConfig(OutputTarget.appleHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      final previousOutput = item.outputPath;
      File(previousOutput)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(const [1]);
      item.status = QueueItemStatus.converted;
      item.completedTarget = OutputTarget.appleHeic;
      item.publishedOutputPaths.add(previousOutput);
      host.notify();
      await pumpDetails(tester, host, size: const Size(1024, 1000));

      await tester.ensureVisible(find.text('重新设置'));
      await tester.tap(find.text('重新设置'));
      await tester.pumpAndSettle();
      expect(item.redoPending, isFalse);
      expect(item.status, QueueItemStatus.converted);

      await tapOutputTarget(tester, OutputTarget.hdrJpeg);
      expect(item.status, QueueItemStatus.pending);
      expect(item.redoPending, isTrue);
      expect(item.redoResultPath, previousOutput);

      // The share action hides on platforms without a file share sheet
      // (Linux), so expectations follow the same gate as the widget.
      final shareMatcher = FileActionService.canShareFiles
          ? findsOneWidget
          : findsNothing;
      final controls = find
          .ancestor(of: find.text('转换选项'), matching: find.byType(ListView))
          .first;
      await tester.drag(controls, const Offset(0, 1000));
      await tester.pumpAndSettle();
      expect(find.text('待重做'), findsOneWidget);
      expect(find.text('上次成品'), findsOneWidget);
      expect(find.text('打开'), findsOneWidget);
      expect(find.text('分享'), shareMatcher);
      expect(find.text('保存'), findsOneWidget);
      expect(find.text('重新转换'), findsOneWidget);
      expect(find.text('转换这张'), findsNothing);

      item.status = QueueItemStatus.running;
      host.notify();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('上次成品'), findsOneWidget);
      expect(find.text('打开'), findsOneWidget);
      expect(find.text('分享'), shareMatcher);
      expect(find.text('保存'), findsNothing);

      item.status = QueueItemStatus.pending;
      host.notify();
      await tester.pumpAndSettle();
      expect(find.text('保存'), findsOneWidget);
      if (FileActionService.canShareFiles) {
        await tester.ensureVisible(find.text('分享'));
        await tester.tap(find.text('分享'));
        await tester.pumpAndSettle();
        expect(host.sharedIds, [item.id]);
      }
    },
  );

  testWidgets('bundled Live Photo result shows package metadata and members', (
    tester,
  ) async {
    final item = detailsItem(temp, appleLivePair: true);
    final config = detailsConfig(OutputTarget.appleHeic)
      ..outputDirectory = '${temp.path}/out';
    final host = FakePhotoDetailsHost(
      item,
      config,
      fallbackDir: '${temp.path}/out',
    );
    final bundle = '${temp.path}/out/photo_iso.pvt';
    final bundledStill = '$bundle${Platform.pathSeparator}photo_iso.heic';
    final bundledMovie = '$bundle${Platform.pathSeparator}photo_iso.mov';
    final metadata = '$bundle${Platform.pathSeparator}metadata.plist';
    item
      ..status = QueueItemStatus.converted
      ..outputPath = bundledStill
      ..completedTarget = OutputTarget.appleHeic
      ..completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
    item.publishedOutputPaths.addAll([
      bundle,
      bundledStill,
      bundledMovie,
      metadata,
    ]);
    host.notify();

    await pumpDetails(tester, host, size: const Size(1024, 1000));

    expect(find.text('实况照片包'), findsOneWidget);
    expect(find.text('组成文件'), findsNWidgets(3));
    expect(
      find.byWidgetPredicate(
        (widget) => widget is SelectableText && widget.data == bundle,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (widget) => widget is SelectableText && widget.data == metadata,
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'running and successful states expose the correct independent actions',
    (tester) async {
      final item = detailsItem(temp, appleLivePair: true);
      final config = detailsConfig(OutputTarget.appleHeic)
        ..outputDirectory = '${temp.path}/out';
      final host = FakePhotoDetailsHost(
        item,
        config,
        fallbackDir: '${temp.path}/out',
      );
      item.status = QueueItemStatus.running;
      host.notify();
      await pumpDetails(tester, host);
      expect(find.text('取消转换'), findsOneWidget);
      await tester.tap(find.text('取消转换'));
      expect(host.cancelledIds, [item.id]);
      expect(find.text('打开'), findsNothing);
      expect(find.text('分享'), findsNothing);
      expect(find.text('保存'), findsNothing);

      item.status = QueueItemStatus.converted;
      item.completedTarget = OutputTarget.appleHeic;
      item.completedAppleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto;
      final completedMovie = item.outputPath.replaceFirst(
        RegExp(r'\.[^.]+$'),
        '.mov',
      );
      item.publishedOutputPaths.addAll([item.outputPath, completedMovie]);
      File(item.outputPath)
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(const [1]);
      File(completedMovie).writeAsBytesSync(const [1]);
      host.notify();
      await tester.pumpAndSettle();
      expect(find.text('重新转换'), findsOneWidget);
      expect(find.text('打开'), findsOneWidget);
      expect(
        find.text('分享'),
        FileActionService.canShareFiles ? findsOneWidget : findsNothing,
      );
      expect(find.text('保存'), findsOneWidget);
      if (FileActionService.canShareFiles) {
        await tester.tap(find.text('分享'));
        await tester.pumpAndSettle();
        expect(host.sharedIds, [item.id]);
      }
      await tester.tap(find.text('重新转换'));
      await tester.pumpAndSettle();
      expect(host.reconvertedIds, [item.id]);
      expect(host.convertedIds, isEmpty);
    },
  );
}
