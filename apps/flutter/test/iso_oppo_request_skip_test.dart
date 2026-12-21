import 'dart:async';
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/import_probe.dart';

import 'native_library.dart';

base class _PickedFile extends PlatformFile {
  _PickedFile(String filePath) : uri = Uri.file(filePath);

  @override
  final Uri uri;

  String get _filePath => uri.toFilePath();

  @override
  String get name => uri.pathSegments.last;

  @override
  XFile get xFile => XFile(_filePath);

  @override
  int? lengthSync() => File(_filePath).lengthSync();

  @override
  Future<int> length() async => File(_filePath).length();

  @override
  Future<Uint8List> readAsBytes() => File(_filePath).readAsBytes();

  @override
  Stream<Uint8List> readAsByteStream() =>
      File(_filePath).openRead().map(Uint8List.fromList);
}

class _MockFilePicker extends FilePickerPlatform with MockPlatformInterfaceMixin {
  List<String> nextPaths = const [];

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus status)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    return [for (final path in nextPaths) _PickedFile(path)];
  }
}

void main() {
  setUp(CheckpointService.resetForTesting);

  late Directory fixtureDir;
  late String isoStillPath;
  final liveStill = Platform.environment['XDREMUX_ISO_LIVE_STILL'];
  final liveMovie = Platform.environment['XDREMUX_ISO_LIVE_MOVIE'];
  final liveSkip = liveStill == null || !File(liveStill).existsSync()
      ? 'needs XDREMUX_ISO_LIVE_STILL'
      : false;

  setUpAll(() {
    final library = nativeCoreLibraryPath();
    expect(File(library).existsSync(), isTrue, reason: library);
    fixtureDir = Directory.systemTemp.createTempSync('xdremux-iso-oppo-fixture-');
    isoStillPath = '${fixtureDir.path}/iso.heic';
    final jpeg = File('integration_test/assets/motion1.jpg');
    expect(jpeg.existsSync(), isTrue, reason: 'repo JPEG fixture is required');
    final report = XdRemuxFFI.convertPipeline(
      jpeg.path,
      isoStillPath,
      outputMode: 'apple',
      oppoCompatibility: 'off',
      oppoCameraTail: 'automatic',
    );
    expect(report['success'], isTrue, reason: '$report');
    expect(XdRemuxFFI.verifyOutput(isoStillPath), isTrue);
  });

  tearDownAll(() {
    if (fixtureDir.existsSync()) {
      fixtureDir.deleteSync(recursive: true);
    }
  });

  Future<void> pumpReal(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 100),
  ]) async {
    await tester.runAsync(() => Future<void>.delayed(duration));
    await tester.pump();
  }

  Future<void> pumpApp(WidgetTester tester, Directory temp) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    await tester.pumpWidget(const XdRemuxApp());
    await pumpReal(tester, const Duration(milliseconds: 200));
    await tester.pump();
  }

  HomePageState homeState(WidgetTester tester) =>
      tester.state<HomePageState>(find.byType(HomePage));

  Future<void> waitIntake(WidgetTester tester, int expectedCount) async {
    final state = homeState(tester);
    for (var i = 0; i < 100; i++) {
      await pumpReal(tester);
      if (state.queueItems.length == expectedCount &&
          state.queueItems.every((item) => !item.admissionCheckInProgress)) {
        break;
      }
    }
    for (var i = 0; i < 50; i++) {
      if (tester.any(find.text('知道了'))) {
        await tester.tap(find.text('知道了'));
        await tester.pump();
      }
      await pumpReal(tester);
      if (homeState(tester).queueIntakeCount == 0) break;
    }
    await tester.pumpAndSettle();
    expect(state.queueItems, hasLength(expectedCount));
  }

  Future<void> dropFiles(
    WidgetTester tester,
    List<String> paths,
    int expectedCount,
  ) async {
    final drop = tester.widget<DragTarget<List<String>>>(
      find.byType(DragTarget<List<String>>),
    );
    drop.onAcceptWithDetails!(
      DragTargetDetails(data: paths, offset: Offset.zero),
    );
    await waitIntake(tester, expectedCount);
  }

  Future<void> pickFiles(
    WidgetTester tester,
    _MockFilePicker picker,
    List<String> paths,
    int expectedCount,
  ) async {
    picker.nextPaths = paths;
    final add = find.byTooltip('添加 HEIC');
    final addFiles = find.text('添加文件');
    if (tester.any(add)) {
      await tester.tap(add);
    } else if (tester.any(addFiles)) {
      await tester.tap(addFiles);
    } else {
      await tester.tap(find.byIcon(Icons.add_photo_alternate).first);
    }
    await waitIntake(tester, expectedCount);
  }

  Future<void> waitRoundDone(WidgetTester tester, HomePageState state) async {
    final previous = state.lastCompletedRound;
    for (var i = 0; i < 900; i++) {
      await pumpReal(tester);
      if (tester.any(find.byType(AlertDialog))) {
        final confirm = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(FilledButton),
        );
        if (tester.any(confirm)) {
          await tester.tap(confirm);
          await tester.pump();
        }
      }
      if (!state.isProcessing &&
          state.lastCompletedRound != null &&
          state.lastCompletedRound != previous) {
        return;
      }
    }
    fail('timed out waiting for conversion');
  }

  RequestedLayers oppoOnLayers() => RequestedLayers(
        outputMode: 'oppo',
        oppoCompat: OppoCompatMode.on.rustValue,
      );

  test('planning reports requestSatisfied for ISO OPPO conversion', () {
    final original = XdRemuxFFI.planOutput(
      isoStillPath,
      outputMode: 'oppo',
      oppoCompatibility: 'on',
      oppoCameraTail: 'automatic',
    );
    expect(original['success'], true, reason: '$original');
    expect(original.containsKey('requestSatisfied'), isTrue, reason: '$original');
    expect(original['requestSatisfied'], isFalse, reason: '$original');
    final probe = ImportProbe.probeSync(isoStillPath, layers: oppoOnLayers());
    expect(probe.isIsoOutput, isTrue);
    expect(
      probe.isRequestedOutput,
      isFalse,
      reason: 'an ISO original is not yet the OPPO request',
    );
  });

  testWidgets(
    'picker and drop keep ISO convertible while default skip admits only OPPO-ready output',
    (tester) async {
      final picker = _MockFilePicker();
      FilePickerPlatform.instance = picker;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-iso-oppo-skip-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'oppoCompatibility': 'on',
        'skipExisting': true,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
        final iso = File('${inputDir.path}/iso.heic');
        await tester.runAsync(() => File(isoStillPath).copy(iso.path));

        await pumpApp(tester, temp);
        await pickFiles(tester, picker, [iso.path], 1);
        var state = homeState(tester);
        expect(state.queueItems, hasLength(1));
        expect(state.conversionConfig.skipExisting, isTrue);

        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        final converted = state.queueItems.single;
        expect(
          converted.status,
          QueueItemStatus.converted,
          reason: converted.errorMessage,
        );
        final output = File(converted.outputPath);
        expect(output.existsSync(), isTrue);
        final readyPlan = XdRemuxFFI.planOutput(
          output.path,
          outputMode: 'oppo',
          oppoCompatibility: 'on',
          oppoCameraTail: 'automatic',
        );
        expect(readyPlan['requestSatisfied'], isTrue, reason: '$readyPlan');

        final qualified = File('${inputDir.path}/ready.heic');
        await tester.runAsync(() => output.copy(qualified.path));
        final readyProbe = ImportProbe.probeSync(
          qualified.path,
          layers: oppoOnLayers(),
        );
        expect(readyProbe.isRequestedOutput, isTrue);

        await dropFiles(tester, [qualified.path], 1);
        expect(
          state.queueItems,
          hasLength(1),
          reason: 'default skip must not queue a file that already satisfies OPPO',
        );

        await pickFiles(tester, picker, [qualified.path], 1);
        expect(state.queueItems, hasLength(1));

        final redo = state.queueItems.single;
        unawaited(state.reconvertQueueItem(redo.id));
        await waitRoundDone(tester, state);
        expect(
          redo.status,
          isNot(QueueItemStatus.skippedExisting),
          reason: 'explicit redo must not skip an already satisfied OPPO file',
        );
        expect(redo.status, QueueItemStatus.converted, reason: redo.errorMessage);
        expect(File(redo.outputPath).existsSync(), isTrue);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
  );

  testWidgets(
    'drop of a standalone ISO HEIC with default skip still queues conversion',
    (tester) async {
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-iso-oppo-drop-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'oppoCompatibility': 'on',
        'skipExisting': true,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
        final iso = File('${inputDir.path}/drop.heic');
        await tester.runAsync(() => File(isoStillPath).copy(iso.path));
        await pumpApp(tester, temp);
        await dropFiles(tester, [iso.path], 1);
        final state = homeState(tester);
        expect(
          state.queueItems.single.inputPath.endsWith('drop.heic'),
          isTrue,
          reason: state.queueItems.single.inputPath,
        );
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          state.queueItems.single.status,
          QueueItemStatus.converted,
          reason: state.queueItems.single.errorMessage,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
  );

  test('live iPhone ISO still is not yet the OPPO request', () {
    if (liveSkip != false) return;
    final original = XdRemuxFFI.planOutput(
      liveStill!,
      outputMode: 'oppo',
      oppoCompatibility: 'on',
      oppoCameraTail: 'automatic',
    );
    expect(original['success'], true, reason: '$original');
    expect(original['requestSatisfied'], isFalse, reason: '$original');
    final probe = ImportProbe.probeSync(liveStill, layers: oppoOnLayers());
    expect(probe.isIsoOutput, isTrue);
    expect(probe.isRequestedOutput, isFalse);
  }, skip: liveSkip);

  testWidgets(
    'live iPhone HEIC converts with default skip and can be redone',
    (tester) async {
      if (liveSkip != false) return;
      final picker = _MockFilePicker();
      FilePickerPlatform.instance = picker;
      final temp = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('xdremux-iso-live-skip-'),
      ))!;
      SharedPreferences.setMockInitialValues({
        'outputDirectory': '${temp.path}/out',
        'outputMode': 'oppo',
        'outputContainer': 'heic',
        'oppoCompatibility': 'on',
        'skipExisting': true,
        'maxConcurrentJobs': 1,
      });
      try {
        final inputDir = Directory('${temp.path}/in')..createSync(recursive: true);
        final iphone = File('${inputDir.path}/iphone.heic');
        await tester.runAsync(() => File(liveStill!).copy(iphone.path));
        await pumpApp(tester, temp);
        await pickFiles(tester, picker, [iphone.path], 1);
        final state = homeState(tester);
        unawaited(state.startBatchConversion());
        await waitRoundDone(tester, state);
        expect(
          state.queueItems.single.status,
          QueueItemStatus.converted,
          reason: state.queueItems.single.errorMessage,
        );
        final output = File(state.queueItems.single.outputPath);
        expect(
          XdRemuxFFI.planOutput(
            output.path,
            outputMode: 'oppo',
            oppoCompatibility: 'on',
            oppoCameraTail: 'automatic',
          )['requestSatisfied'],
          isTrue,
        );
        unawaited(state.reconvertQueueItem(state.queueItems.single.id));
        await waitRoundDone(tester, state);
        expect(
          state.queueItems.single.status,
          isNot(QueueItemStatus.skippedExisting),
        );
        expect(state.queueItems.single.status, QueueItemStatus.converted);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => temp.delete(recursive: true));
      }
    },
    skip: liveSkip != false,
  );

  test(
    'Google HEIC re-export of a previous iPhone pair keeps one readable video',
    () {
      if (liveSkip != false ||
          liveMovie == null ||
          !File(liveMovie).existsSync()) {
        return;
      }
      final tmp = Directory.systemTemp.createTempSync('xdremux-iso-gheic-');
      try {
        final first = '${tmp.path}/first_MP.heic';
        final firstReport = XdRemuxFFI.exportGoogleMotionPhoto(
          liveStill!,
          liveMovie,
          first,
          'google-heic',
        );
        expect(firstReport['success'], isTrue, reason: '$firstReport');
        final again = '${tmp.path}/again_MP.heic';
        final againReport = XdRemuxFFI.exportGoogleMotionPhoto(
          first,
          liveMovie,
          again,
          'google-heic',
        );
        expect(againReport['success'], isTrue, reason: '$againReport');
        expect(
          XdRemuxFFI.verifyGoogleMotionPhotoOutput(again, 'google-heic'),
          isTrue,
        );
        final bytes = File(again).readAsBytesSync();
        final mpvd = 'mpvd'.codeUnits;
        var count = 0;
        for (var i = 0; i <= bytes.length - 4; i++) {
          if (bytes[i] == mpvd[0] &&
              bytes[i + 1] == mpvd[1] &&
              bytes[i + 2] == mpvd[2] &&
              bytes[i + 3] == mpvd[3]) {
            count++;
          }
        }
        expect(count, 1);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    },
    skip: liveSkip != false || liveMovie == null
        ? 'needs XDREMUX_ISO_LIVE_STILL and XDREMUX_ISO_LIVE_MOVIE'
        : false,
  );
}
