import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/services/photo_preview.dart';
import 'package:xdremux/widgets/harmony_photo.dart';

void main() {
  testWidgets(
    'native HDR surface follows the retained Flutter layer and detaches',
    (tester) async {
      const channel = MethodChannel(photoPreviewViewType);
      final calls = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Future<void> move(double offset, double scale, {int id = 7}) async {
        await tester.pumpWidget(
          Align(
            alignment: Alignment.topLeft,
            child: Transform.translate(
              offset: Offset(25, offset),
              child: Transform.scale(
                alignment: Alignment.topLeft,
                scale: scale,
                child: RepaintBoundary(
                  child: SizedBox(
                    width: 140,
                    height: 80,
                    child: HarmonyPhoto(id: id),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      await move(30, 1);
      expect(calls.single.method, 'place');
      final surface = calls.single.arguments['surface'] as int;
      expect(calls.single.arguments, {
        'id': 7,
        'surface': surface,
        'x': 25,
        'y': 30,
        'width': 140,
        'height': 80,
      });
      await move(30, 1);
      expect(calls, hasLength(1));
      await move(-10, 2);
      expect(calls.last.arguments, {
        'id': 7,
        'surface': surface,
        'x': 25,
        'y': -10,
        'width': 280,
        'height': 160,
      });
      final beforeSwap = calls.length;
      await move(-10, 2, id: 9);
      expect(calls.last.method, 'place');
      expect(calls.last.arguments['id'], 9);
      expect(calls.last.arguments['surface'], surface);
      expect(calls.length, beforeSwap + 1);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(calls.last.method, 'hide');
      expect(calls.last.arguments, surface);
    },
  );
}
