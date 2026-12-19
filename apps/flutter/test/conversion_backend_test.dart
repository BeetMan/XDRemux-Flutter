import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/services/conversion_backend.dart';

void main() {
  test('full chroma is opt-in and survives a settings copy', () {
    expect(ConversionConfig().gainMap444, isFalse);
    expect(ConversionConfig.fromJson({}).gainMap444, isFalse);
    final config = ConversionConfig(gainMap444: true);
    expect(ConversionConfig.fromJson(config.copy().toJson()).gainMap444, isTrue);
  });

  test('language selection survives config round-trip', () {
    final config = ConversionConfig(language: AppLanguage.english);
    final restored = ConversionConfig.fromJson(config.toJson());
    expect(restored.language, AppLanguage.english);
  });

  test('Rust is the default backend and survives config round-trip', () {
    final config = ConversionConfig();
    expect(config.backend, ConversionBackend.rust);
    expect(config.outputMode, OutputMode.oppo);

    final restored = ConversionConfig.fromJson(config.toJson());
    expect(restored.backend, ConversionBackend.rust);
    expect(restored.outputMode, OutputMode.oppo);
  });

  test('OPPO and Apple output modes survive config round-trip', () {
    final config = ConversionConfig(
      outputMode: OutputMode.apple,
      oppoCompatibility: OppoCompatMode.off,
      oppoCameraTail: OppoCameraTailMode.off,
    );
    final restored = ConversionConfig.fromJson(config.toJson());
    expect(restored.outputMode, OutputMode.apple);
    expect(restored.oppoCompatibility, OppoCompatMode.off);
    expect(restored.oppoCameraTail, OppoCameraTailMode.off);
  });

  test('Apple feature flags survive config round-trip on Rust', () {
    final config = ConversionConfig(
      backend: ConversionBackend.swift,
      applePhotographicStyles: true,
      applePortrait: true,
    );
    final restored = ConversionConfig.fromJson(config.toJson());
    expect(restored.backend, ConversionBackend.rust);
    expect(restored.applePhotographicStyles, isTrue);
    expect(restored.applePortrait, isTrue);

    final legacy = ConversionConfig.fromJson({
      'outputMode': 'oppo',
      'strictTmap': true,
    });
    expect(legacy.outputMode, OutputMode.oppo);
    expect(legacy.toJson().containsKey('strictTmap'), isFalse);
  });

  test('Rust Apple feature requests are available independently of Swift', () {
    const request = ConversionRequest(
      id: 'rust-apple-features-test',
      backend: ConversionBackend.rust,
      outputMode: OutputMode.apple,
      inputPath: 'input.heic',
      outputPath: 'output.heic',
      oppoCompat: 0,
      oppoCameraTail: 0,
      applePhotographicStyles: true,
      applePortrait: true,
    );
    expect(request.applePhotographicStyles, isTrue);
    expect(request.applePortrait, isTrue);
  });

  test(
    'workflow watermark policy defaults to preserve and exposes isolate',
    () {
      const request = ConversionRequest(
        id: 'workflow-test',
        backend: ConversionBackend.rust,
        inputPath: 'input.heic',
        outputPath: 'output.heic',
        oppoCompat: 0,
        oppoCameraTail: 0,
      );
      expect(request.appleWatermarkPolicy, AppleWatermarkPolicy.preserve);
      const isolated = ConversionRequest(
        id: 'workflow-isolate-test',
        backend: ConversionBackend.rust,
        inputPath: 'input.heic',
        outputPath: 'output.heic',
        oppoCompat: 0,
        oppoCameraTail: 0,
        appleWatermarkPolicy: AppleWatermarkPolicy.isolate,
      );
      expect(isolated.appleWatermarkPolicy, AppleWatermarkPolicy.isolate);
    },
  );

  test('Swift visibility follows Apple platform gating', () {
    final capabilities = BackendCapabilities.forCurrentPlatform();
    expect(capabilities.swiftVisible, Platform.isMacOS || Platform.isIOS);
    expect(capabilities.isAvailable(ConversionBackend.rust), isTrue);
    expect(capabilities.isAvailable(ConversionBackend.swift), isFalse);
    expect(capabilities.swiftPhotographicStyles, isFalse);
    expect(capabilities.swiftPortrait, isFalse);
  });

  test('backend result exposes cancellation and validation state', () {
    final result = BackendConversionResult.failure(
      ConversionBackend.swift,
      'not linked',
      cancelled: true,
    );
    expect(result.toMap(), containsPair('cancelled', true));
    expect(result.toMap(), containsPair('backend', 'swift'));
    expect(result.outputValid, isNull);
  });

  test('RustConversionBackend PS3 failure preserves pre-existing target atomically', () async {
    final tmp = Directory.systemTemp.createTempSync('flutter_ps3_atomic_');
    try {
      final target = File('${tmp.path}/existing.heic')
        ..writeAsBytesSync([0x11, 0x22, 0x33, 0x44]);
      final missingInput = '${tmp.path}/missing.heic';
      final backend = RustConversionBackend();
      final result = await backend.convert(
        ConversionRequest(
          id: 'ps3-missing',
          backend: ConversionBackend.rust,
          outputMode: OutputMode.apple,
          inputPath: missingInput,
          outputPath: target.path,
          oppoCompat: 0,
          oppoCameraTail: 0,
          applePhotographicStyles: true,
          applePhotographicStyles3: true,
        ),
      );
      expect(result.success, isFalse);
      expect(result.errorMessage, isNotEmpty);
      expect(target.readAsBytesSync(), [0x11, 0x22, 0x33, 0x44]);
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });
}
