import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/photo_details_service.dart';

void main() {
  group('PhotoDetailsModel', () {
    test('reports gain map format, linear headroom and signed gain', () {
      final iso = PhotoDetailsModel.fromJson({
        'success': true,
        'hdrKind': 'iso',
        'edrScale': 3.765441,
        'gainMapMax': 1.912819,
      });
      expect(iso.hdrFormatLabel(), 'ISO HDR (ISO 21496-1)');
      expect(iso.edrScaleLabel, '3.77×');
      expect(iso.gainMapMaxLabel, '+1.91 EV');
      const jpeg = PhotoDetailsModel(success: true, hdrKind: 'uhdr-jpeg');
      expect(jpeg.hdrFormatLabel(), 'Ultra HDR JPEG');
      const apple = PhotoDetailsModel(success: true, hdrKind: 'apple');
      expect(apple.hdrFormatLabel(), 'Apple HDR Gain Map');
      expect(apple.edrScaleLabel, '-');
      expect(apple.gainMapMaxLabel, '-');
      const inverse = PhotoDetailsModel(success: true, gainMapMax: -1.5);
      expect(inverse.gainMapMaxLabel, '-1.50 EV');
      const partial = PhotoDetailsModel(success: true, hdrKind: 'iso', hdrParseError: 'invalid tmap');
      expect(partial.hdrFormatLabel(), 'ISO HDR (ISO 21496-1)');
    });

    test('fromJson deserializes all fields', () {
      final json = {
        'success': true,
        'errorMessage': null,
        'make': 'OPPO',
        'model': 'OPPO Find X10',
        'dateTime': '2026:02:18 13:45:00',
        'exposureTime': '1/176s',
        'fNumber': 'f/1.6',
        'iso': '50',
        'focalLength': '6.1mm',
        'focalLength35mm': '23mm',
        'exposureBias': '+0.0 EV',
        'width': 4352,
        'height': 5780,
        'hdrKind': 'uhdr',
        'edrScale': 4.90,
        'gainMapMax': 2.30,
      };

      final details = PhotoDetailsModel.fromJson(json);

      expect(details.success, isTrue);
      expect(details.model, 'OPPO Find X10');
      expect(details.fNumber, 'f/1.6');
      expect(details.exposureTime, '1/176s');
      expect(details.iso, '50');
      expect(details.focalLengthSummary, '6.1mm (等效 23mm)');
      expect(details.dimensionsSummary, '4352 × 5780 (25.2 MP)');
      expect(details.hdrKind, 'uhdr');
      expect(details.edrScale, 4.90);
      expect(details.gainMapMax, 2.30);
    });

    test('focalLengthSummary falls back to single focal length', () {
      const details = PhotoDetailsModel(
        success: true,
        focalLength: '24mm',
      );
      expect(details.focalLengthSummary, '24mm');
    });

    test('HDR parse error survives JSON and keeps camera details', () {
      final details = PhotoDetailsModel.fromJson({
        'success': true,
        'model': 'Test camera',
        'hdrParseError': 'unsupported ISO JPEG minimum version 2; no Adobe XMP fallback',
      });
      expect(details.success, isTrue);
      expect(details.model, 'Test camera');
      expect(details.hdrParseError, contains('minimum version 2'));
      expect(details.hdrFormatLabel(), 'HDR 解析失败');
    });

    test('SDR and unreadable input have distinct HDR labels', () {
      expect(const PhotoDetailsModel(success: true).hdrFormatLabel(), '无 (SDR)');
      expect(const PhotoDetailsModel(success: false).hdrFormatLabel(), '无法读取');
      expect(const PhotoDetailsModel(success: true, hdrKind: 'uhdr').hdrFormatLabel(), 'ProXDR (UHDR)');
    });

    test('dimensionsSummary calculates megapixel accurately', () {
      const details = PhotoDetailsModel(
        success: true,
        width: 4000,
        height: 3000,
      );
      expect(details.dimensionsSummary, '4000 × 3000 (12.0 MP)');
    });
  });

  group('PhotoDetailsService', () {
    test('inspect missing file returns failure without crashing', () {
      final details = PhotoDetailsService.inspect('non_existent_file.jpg');
      expect(details.success, isFalse);
      expect(details.errorMessage, isNotNull);
    });
  });
}
