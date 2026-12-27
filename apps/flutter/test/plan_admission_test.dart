import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/services/plan_admission.dart';

Map<String, dynamic> plan({
  String hdrKind = 'iso',
  bool? convertible,
  String? error,
  String? kind,
  bool success = true,
}) =>
    <String, dynamic>{
      'success': success,
      'convertible': convertible,
      'convertError': error,
      'refusalKind': kind,
      'classification': <String, dynamic>{'hdrKind': hdrKind},
    };

void main() {
  test(
    'missing Portable profiles give the same next step in verification and planning',
    () {
      final previous = uiLanguage;
      addTearDown(() => setUiLanguage(previous));
      const error = "Profile 'high-quality' not found in models.json";
      final denied = plan(convertible: false, error: error, kind: 'request');
      setUiLanguage(AppLanguage.chinese);
      final refusal = planRefusal(denied)!;
      expect(refusal.kind, PlanRefusalKind.request);
      expect(refusal.reason, portableModelError(error));
      expect(refusal.message, contains('high-quality'));
      expect(refusal.message, contains('切换模型档位'));
      setUiLanguage(AppLanguage.english);
      expect(planRefusal(denied)!.reason, contains('Choose another profile'));
      expect(
        portableModelError('Portable file /models/person.onnx: not found'),
        contains('person.onnx'),
      );
    },
  );

  test('a photo the settings cannot serve carries the core reason', () {
    final refusal = planRefusal(
      plan(
        convertible: false,
        error: 'MakerNote tag 49 cannot be merged',
        kind: 'request',
      ),
    );
    expect(refusal, isNotNull);
    expect(refusal!.kind, PlanRefusalKind.request);
    expect(refusal.reason, 'MakerNote tag 49 cannot be merged');
    expect(refusal.message, contains('MakerNote tag 49'));
  });

  test('a damaged standard HDR file is told apart from a refused request', () {
    final refusal = planRefusal(
      plan(convertible: false, error: 'no gain map item', kind: 'unusable'),
    );
    expect(refusal!.kind, PlanRefusalKind.unusable);
    expect(refusal.message, contains('no gain map item'));
  });

  test('a report without a kind is a refused request, never a damaged file', () {
    expect(planRefusal(plan(convertible: false, error: 'why'))!.kind,
        PlanRefusalKind.request);
  });

  test('convertible, failed and non-standard plans keep the queue admission', () {
    expect(planRefusal(plan(convertible: true)), isNull);
    expect(planRefusal(plan(success: false, convertible: false, error: 'x')),
        isNull);
    expect(
      planRefusal(
        plan(hdrKind: 'uhdr', convertible: false, error: 'x', kind: 'request'),
      ),
      isNull,
    );
    expect(planRefusal(null), isNull);
    expect(planRefusal(const <String, dynamic>{}), isNull);
  });
}
