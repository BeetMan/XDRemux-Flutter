import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/import_probe.dart';

void main() {
  test('HEIF decoder survives config storage and changes the admission plan', () {
    final config = ConversionConfig.fromJson({});
    expect(ConversionConfig().heifDecoder, 'libheif');
    expect(config.heifDecoder, 'libheif');
    final original = RequestedLayers.of(config);
    config.heifDecoder = 'rust';
    final saved = ConversionConfig.fromJson(config.toJson());
    final next = RequestedLayers.of(saved);
    expect(next.heifDecoder, 'rust');
    expect(
      requestedLayersFingerprint(next),
      isNot(requestedLayersFingerprint(original)),
    );
  });
}
