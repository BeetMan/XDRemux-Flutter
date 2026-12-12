import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';

void main() {
  final edited = Platform.environment['XDREMUX_OPPO_EDITED'];
  final original = Platform.environment['XDREMUX_OPPO_PORTRAIT'];
  testWidgets('OPPO edits without depth fail individually in a portrait batch', (
    tester,
  ) async {
    final temp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('xdremux-oppo-'),
    ))!;
    SharedPreferences.setMockInitialValues({
      'outputDirectory': temp.path,
      'outputMode': 'apple',
      'applePortrait': true,
      'skipExisting': false,
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );
    try {
      await tester.pumpWidget(const XdRemuxApp());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
      final drop = tester.widget<DragTarget<List<String>>>(
        find.byType(DragTarget<List<String>>),
      );
      await tester.runAsync(() async {
        drop.onAcceptWithDetails!(
          DragTargetDetails(data: [edited!, original!], offset: Offset.zero),
        );
        for (var i = 0; i < 80 && !tester.any(find.byType(AlertDialog)); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
      });
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('无法转换为 Apple 人像'), findsOneWidget);
      final message = tester
          .widget<Text>(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.textContaining('OPPO 相册编辑版'),
            ),
          )
          .data!;
      expect(message, contains(File(edited!).uri.pathSegments.last));
      expect(message, isNot(contains(File(original!).uri.pathSegments.last)));
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();
      expect(find.textContaining('OPPO 相册编辑版'), findsOneWidget);
      expect(
        find.textContaining(File(edited).uri.pathSegments.last),
        findsWidgets,
      );
      expect(
        find.textContaining(File(original).uri.pathSegments.last),
        findsWidgets,
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
        tester
            .widgetList<FloatingActionButton>(find.byType(FloatingActionButton))
            .singleWhere((b) => b.heroTag == 'duo-primary-action')
            .onPressed!();
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump(const Duration(milliseconds: 100));
          if (tester.any(find.text('✓ 1'))) break;
        }
        expect(find.text('✓ 1'), findsOneWidget);
        expect(find.textContaining('OPPO 相册编辑版'), findsOneWidget);
        final files = temp
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.toLowerCase().endsWith('.heic'));
        expect(files.length, 1);
        expect(
          files.single.path,
          endsWith(
            '${File(original).uri.pathSegments.last.split('.').first}_iso.heic',
          ),
        );
      });
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => temp.delete(recursive: true));
    }
  }, skip: edited == null || original == null);
}
