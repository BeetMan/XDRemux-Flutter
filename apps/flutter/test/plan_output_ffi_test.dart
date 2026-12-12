import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/services/plan_admission.dart';

/// Needs the compiled core and a photo the Styles request cannot serve:
/// ```
/// XDREMUX_IMG0015_SAMPLE="/path/IMG_0015.HEIC" flutter test --no-pub test/plan_output_ffi_test.dart
/// ```
void main() {
  final sample = Platform.environment['XDREMUX_IMG0015_SAMPLE'];
  test('the queue learns from the core, before any run, why a photo stays as it is', () {
    const options = <String, dynamic>{
      'outputMode': 'apple',
      'oppoCompatibility': 'off',
      'oppoCameraTail': 'off',
    };
    final styled = XdRemuxFFI.planOutput(
      sample!,
      oppoCompatibility: 'off',
      oppoCameraTail: 'off',
      outputMode: 'apple',
      applePhotographicStyles: true,
    );
    expect(styled['success'], true, reason: '$styled');
    final refusal = planRefusal(styled);
    expect(refusal, isNotNull, reason: '$styled');
    expect(refusal!.kind, PlanRefusalKind.request);
    expect(refusal.reason, isNotEmpty);

    // The same photo converts when the settings do not ask for that layer.
    final plain = XdRemuxFFI.planOutput(
      sample,
      oppoCompatibility: options['oppoCompatibility'] as String,
      oppoCameraTail: options['oppoCameraTail'] as String,
      outputMode: options['outputMode'] as String,
    );
    expect(planRefusal(plain), isNull, reason: '$plain');
  }, skip: sample == null ? 'needs XDREMUX_IMG0015_SAMPLE' : false);
}
