import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/services/plan_admission.dart';

/// Needs the compiled core and an iPhone 16e sample (`IMG_0015.HEIC`):
/// ```
/// XDREMUX_IMG0015_SAMPLE="/path/IMG_0015.HEIC" flutter test --no-pub test/plan_output_ffi_test.dart
/// ```
void main() {
  final sample = Platform.environment['XDREMUX_IMG0015_SAMPLE'];
  test('IMG_0015 plans convertible with Styles and refuses incompatible JPEG+Styles', () {
    // With Apple MakerNote tag 49 recognized as relocatable, IMG_0015 plans
    // convertible for Photographic Styles.
    final styled = XdRemuxFFI.planOutput(
      sample!,
      oppoCompatibility: 'off',
      oppoCameraTail: 'off',
      outputMode: 'apple',
      applePhotographicStyles: true,
    );
    expect(styled['success'], true, reason: '$styled');
    expect(planRefusal(styled), isNull, reason: '$styled');

    // Asking for an incompatible combination (HDR JPEG + Apple Styles) is
    // refused by the core's plan before any run starts.
    final refused = XdRemuxFFI.planOutput(
      sample,
      oppoCompatibility: 'off',
      oppoCameraTail: 'off',
      outputMode: 'apple',
      outputContainer: 'jpeg',
      applePhotographicStyles: true,
    );
    expect(refused['success'], true, reason: '$refused');
    final refusal = planRefusal(refused);
    expect(refusal, isNotNull, reason: '$refused');
    expect(refusal!.kind, PlanRefusalKind.request);
    expect(refusal.reason, isNotEmpty);
  }, skip: sample == null ? 'needs XDREMUX_IMG0015_SAMPLE' : false);
}
