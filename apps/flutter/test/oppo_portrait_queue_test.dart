import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/checkpoint_service.dart';

void main() {
  setUp(CheckpointService.resetForTesting);
  final edited = Platform.environment['XDREMUX_OPPO_EDITED'];
  final original = Platform.environment['XDREMUX_OPPO_PORTRAIT'];
  final truncated = Platform.environment['XDREMUX_OPPO_TRUNCATED'];

  String fileName(String path) => File(path).uri.pathSegments.last;
  String outputName(String path) {
    final name = fileName(path);
    return '${name.substring(0, name.lastIndexOf('.'))}_iso.heic';
  }

  HomePageState home(WidgetTester tester) =>
      tester.state<HomePageState>(find.byType(HomePage));

  Future<void> waitFor(
    WidgetTester tester,
    bool Function() ready,
    String description,
  ) async {
    for (var i = 0; i < 600; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (ready()) return;
    }
    fail('Timed out waiting for $description');
  }

  Future<Directory> setupQueue(
    WidgetTester tester, {
    required bool portrait,
  }) async {
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-oppo-'),
    ))!;
    SharedPreferences.setMockInitialValues({
      'outputDirectory': temp.path,
      'outputMode': 'apple',
      'applePortrait': portrait,
      'skipExisting': false,
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    await tester.pumpWidget(const XdRemuxApp());
    await waitFor(tester, () => home(tester).canEditQueue, 'empty queue');
    return temp;
  }

  Future<void> flushCheckpoint(WidgetTester tester) async {
    var saved = false;
    CheckpointService.pendingWritesForTesting.then((_) => saved = true);
    await waitFor(tester, () => saved, 'checkpoint writes');
  }

  Future<void> disposeQueue(WidgetTester tester, Directory temp) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await flushCheckpoint(tester);
    CheckpointService.resetForTesting();
    await tester.runAsync(() => temp.delete(recursive: true));
  }

  void drop(WidgetTester tester, List<String> paths) {
    final target = tester.widget<DragTarget<List<String>>>(
      find.byType(DragTarget<List<String>>),
    );
    target.onAcceptWithDetails!(
      DragTargetDetails(data: paths, offset: Offset.zero),
    );
  }

  Future<void> convertBatch(WidgetTester tester, {required bool mixed}) async {
    final state = home(tester);
    await waitFor(
      tester,
      () => state.canEditQueue && state.queueItems.isNotEmpty,
      'intake',
    );
    tester
        .widgetList<FloatingActionButton>(find.byType(FloatingActionButton))
        .singleWhere((b) => b.heroTag == 'duo-primary-action')
        .onPressed!();
    if (mixed) {
      final confirm = find.text('只转换可处理的 1 张');
      await waitFor(
        tester,
        () => tester.any(confirm),
        'mixed-batch confirmation',
      );
      await tester.pumpAndSettle();
      await tester.tap(confirm);
    }
    await waitFor(
      tester,
      () => state.canEditQueue && state.lastCompletedRound != null,
      'conversion',
    );
    expect(find.text('✓ 1'), findsOneWidget);
  }

  void expectHdrOnly(QueueItem item) {
    expect(item.status, QueueItemStatus.converted, reason: item.errorMessage);
    expect(item.publishedOutputPaths, [item.outputPath]);
    expect(fileName(item.outputPath), outputName(item.inputPath));
    expect(XdRemuxFFI.verifyOutput(item.outputPath), isTrue);
    expect(XdRemuxFFI.verifyPortraitOutput(item.outputPath), isFalse);
  }

  testWidgets('OPPO portrait batch keeps rejected items after restart', (
    tester,
  ) async {
    final temp = await setupQueue(tester, portrait: true);
    try {
      final keptTarget = File(
        '${temp.path}${Platform.pathSeparator}${outputName(truncated!)}',
      );
      const keptBytes = [0x4b, 0x45, 0x45, 0x50];
      keptTarget.writeAsBytesSync(keptBytes);
      drop(tester, [edited!, original!, truncated]);
      await waitFor(
        tester,
        () => tester.any(find.text('无法启用人像模式')),
        'portrait refusal',
      );
      await tester.pumpAndSettle();
      final message = tester
          .widget<Text>(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('OPPO 相册编辑版'),
            ),
          )
          .data!;
      expect(message, contains(fileName(edited)));
      expect(message, contains(fileName(truncated)));
      expect(message, contains('景深数据不完整'));
      expect(message, isNot(contains(fileName(original))));
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();

      await convertBatch(tester, mixed: true);
      final outputs = temp
          .listSync(recursive: true)
          .whereType<File>()
          .where(
            (f) =>
                f.path.toLowerCase().endsWith('.heic') &&
                f.path != keptTarget.path,
          );
      final output = outputs.single;
      expect(fileName(output.path), outputName(original));
      final bytes = output.readAsBytesSync();
      expect(keptTarget.readAsBytesSync(), keptBytes);

      // The success counter may precede the last checkpoint write.
      await flushCheckpoint(tester);
      final saved = await tester.runAsync(CheckpointService.load);
      expect(saved?.completedCount, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(const XdRemuxApp());
      await waitFor(
        tester,
        () => tester.any(find.text('恢复')),
        'restore dialog',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复'));
      final state = home(tester);
      await waitFor(
        tester,
        () =>
            state.queueItems.length == 3 &&
            state.canEditQueue &&
            state.queueItems.every((item) => !item.admissionCheckInProgress),
        'restored admissions',
      );
      final items = {for (final item in state.queueItems) item.inputPath: item};
      final camera = items[original]!;
      final edit = items[edited]!;
      final damaged = items[truncated]!;
      expect(camera.status, QueueItemStatus.converted);
      expect(camera.publishedOutputPaths, [output.path]);
      expect(XdRemuxFFI.verifyPortraitOutput(camera.outputPath), isTrue);
      expect(edit.status, QueueItemStatus.failed);
      expect(edit.errorMessage, contains('OPPO 相册编辑版'));
      expect(edit.publishedOutputPaths, isEmpty);
      expect(damaged.status, QueueItemStatus.failed);
      expect(damaged.errorMessage, contains('景深数据不完整'));
      expect(damaged.publishedOutputPaths, isEmpty);
      expect(keptTarget.readAsBytesSync(), keptBytes);

      // Disable Portrait only on the edit, leaving its two queue mates alone.
      expect(
        state.updatePhotoOptionsForItem(
          edit.id,
          (o) => o.copyWith(applePortrait: false),
        ),
        isTrue,
      );
      await waitFor(
        tester,
        () =>
            !edit.admissionCheckInProgress &&
            edit.status == QueueItemStatus.pending,
        'edited HDR admission',
      );
      final retry = state.convertQueueItem(edit.id);
      await waitFor(
        tester,
        () => state.canEditQueue && edit.status.isTerminal,
        'edited HDR retry',
      );
      await retry;
      expectHdrOnly(edit);
      expect(damaged.status, QueueItemStatus.failed);
      expect(keptTarget.readAsBytesSync(), keptBytes);
      expect(output.readAsBytesSync(), bytes);
    } finally {
      await disposeQueue(tester, temp);
    }
  }, skip: edited == null || original == null || truncated == null);

  testWidgets('OPPO edited photo converts via HDR when portrait is off', (
    tester,
  ) async {
    final temp = await setupQueue(tester, portrait: false);
    try {
      drop(tester, [edited!]);
      await convertBatch(tester, mixed: false);
      expectHdrOnly(home(tester).queueItems.single);
    } finally {
      await disposeQueue(tester, temp);
    }
  }, skip: edited == null);
}
