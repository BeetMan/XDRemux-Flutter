import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/widgets/queue_card_motion.dart';

void main() {
  testWidgets(
    'OHOS reads the platform flag and Flutter honors local motion settings',
    (tester) async {
      final dispatcher = tester.platformDispatcher;
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      for (final reduced in [true, false]) {
        // Capture a local preference opposite to the current platform flag.
        // Flutter 3.41 reads it live, while newer SDKs keep the snapshot.
        dispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(
          reduceMotion: !reduced,
        );
        final local = MediaQueryData.fromView(tester.view);
        expect(local.reduceMotion, !reduced);
        dispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(
          reduceMotion: reduced,
        );
        expect(OhosMediaQueryMotion(local).reduceMotion, reduced);

        late bool result;
        await tester.pumpWidget(
          MediaQuery(
            data: local,
            child: Builder(
              builder: (context) {
                result = reduceQueueMotion(context);
                return const SizedBox();
              },
            ),
          ),
        );
        expect(result, local.reduceMotion);
      }
    },
  );
}
