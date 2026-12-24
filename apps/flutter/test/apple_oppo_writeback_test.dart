import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/apple_oppo_workflow_service.dart';

void main() {
  test('desktop Apple and OPPO use the selected switch with a donor', () {
    for (final mode in OutputMode.values) {
      for (final restore in [false, true]) {
        final options = AppleOppoWorkflowService.writebackOptions(
          outputMode: mode,
          restoreWatermark: restore,
          hasDonor: true,
          isIOS: false,
        );
        expect(options.canRestore, isTrue);
        expect(options.restore, restore);
        expect(options.passthrough, isFalse);
      }
    }
  });

  test(
    'iOS Apple restores only with both an original and an enabled switch',
    () {
      for (final hasDonor in [false, true]) {
        for (final restore in [false, true]) {
          final options = AppleOppoWorkflowService.writebackOptions(
            outputMode: OutputMode.apple,
            restoreWatermark: restore,
            hasDonor: hasDonor,
            isIOS: true,
          );
          expect(options.canRestore, hasDonor);
          expect(options.restore, hasDonor && restore);
          expect(options.passthrough, !(hasDonor && restore));
        }
      }
    },
  );

  test('desktop Apple without an original keeps the returned image', () {
    final options = AppleOppoWorkflowService.writebackOptions(
      outputMode: OutputMode.apple,
      restoreWatermark: true,
      hasDonor: false,
      isIOS: false,
    );
    expect(options.canRestore, isFalse);
    expect(options.restore, isFalse);
    expect(options.passthrough, isFalse);
  });

  test(
    'OPPO always writes the camera footer, independently of raster restoration',
    () {
      for (final restore in [false, true]) {
        final options = AppleOppoWorkflowService.writebackOptions(
          outputMode: OutputMode.oppo,
          restoreWatermark: restore,
          hasDonor: true,
          isIOS: true,
        );
        expect(options.restore, restore);
        expect(options.passthrough, isFalse);
      }
    },
  );

  test(
    'OPPO output still requires its original with restoration off',
    () async {
      await expectLater(
        AppleOppoWorkflowService.writebackReturnedPhoto(
          donorPath: null,
          returnedPath: 'returned.heic',
          outputPath: 'out.heic',
          outputMode: OutputMode.oppo,
          restoreWatermark: false,
        ),
        throwsA(isA<AppleOppoWorkflowException>()),
      );
    },
  );
}
