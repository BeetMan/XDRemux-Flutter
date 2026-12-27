import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/services/conversion_backend.dart';
import 'package:xdremux/services/import_probe.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/ui/primitives/coloros_button.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';
import 'package:xdremux/widgets/photo_conversion_options.dart';
import 'package:xdremux/widgets/styles3_options_field.dart';

void main() {
  const portable = Styles3Options(
    backend: Styles3Backend.portable,
    modelsDir: '/my local/models',
    modelProfile: 'high-quality',
  );

  test(
    'desktop inference settings persist and per-photo overrides are frozen',
    () async {
      SharedPreferences.setMockInitialValues({});
      final config = await XdRemuxService.loadConfig();
      expect(config.styles3Options, const Styles3Options());
      config
        ..outputTarget = OutputTarget.appleHeic
        ..applePhotographicStyles3 = true
        ..styles3Options = portable;
      await XdRemuxService.saveConfig(config);
      expect((await XdRemuxService.loadConfig()).styles3Options, portable);
      final snapshot = PhotoOptions.fromConfig(
        ConversionConfig.fromJson(config.toJson()),
      );
      final saved = PhotoOptions.fromJson(snapshot.toJson());
      expect(saved, snapshot);
      config.styles3Options = const Styles3Options();
      final single = PhotoSettingsResolver.resolve(config, photoOptions: saved);
      expect(single.effectiveConfig.styles3Options, portable);
      final layers = RequestedLayers.of(single.effectiveConfig);
      expect(
        requestedLayersFingerprint(layers),
        isNot(requestedLayersFingerprint(RequestedLayers.of(config))),
      );
      final copy = degradeRequestedLayersForSource(
        layers,
        hasAppleLivePair: true,
        hdrKind: 'iso',
        sourceStyles: 3,
        sourcePortrait: true,
      );
      expect(copy.portableRedo, isTrue);
      expect(copy.styles3Options, portable);
      expect(Styles3Options.fromJson({}).request, isEmpty);
      final jpeg = PhotoSettingsResolver.resolve(
        config,
        photoOptions: saved.copyWith(outputTarget: OutputTarget.hdrJpeg),
      );
      expect(RequestedLayers.of(jpeg.effectiveConfig).portableRedo, isFalse);
    },
  );

  testWidgets(
    'Styles 3 controls fit narrow windows and select a local profile',
    (tester) async {
      var value = const Styles3Options();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(2)),
              child: SizedBox(
                width: 310,
                child: SingleChildScrollView(
                  child: StatefulBuilder(
                    builder: (context, update) => PhotoConversionOptionsEditor(
                      outputTarget: OutputTarget.appleHeic,
                      jpegQuality: 95,
                      applePhotographicStyles: true,
                      applePhotographicStyles3: true,
                      applePortrait: false,
                      gainMap444: false,
                      styles3Options: value,
                      onStyles3OptionsChanged: (next) =>
                          update(() => value = next),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> choose(String key, String label) async {
        final picker = find.byKey(ValueKey(key));
        await tester.ensureVisible(picker);
        await tester.pumpAndSettle();
        await tester.tap(picker);
        await tester.pumpAndSettle();
        final menu = find.byKey(const Key('coloros-options'));
        expect(menu, findsOneWidget);
        await tester.tap(find.descendant(of: menu, matching: find.text(label)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await choose('styles3-backend', 'Portable');
      expect(value.backend, Styles3Backend.portable);
      await choose('styles3-profile', 'high-quality');
      expect(value.modelProfile, 'high-quality');
      expect(find.byKey(const ValueKey('styles3-verify')), findsOneWidget);
    },
  );

  testWidgets('folder reset preserves profile and follows the selected photo', (
    tester,
  ) async {
    var value = portable;
    Future<void> show({required bool editable}) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => Styles3OptionsField(
              value: value,
              onChanged: editable ? (next) => update(() => value = next) : null,
            ),
          ),
        ),
      ),
    );
    final reset = find.byKey(const ValueKey('styles3-reset-dir'));
    final backend = find.byKey(const ValueKey('styles3-backend'));
    final profile = find.byKey(const ValueKey('styles3-profile'));
    await show(editable: false);
    expect(
      tester.widget<ColorOsDropdown<Styles3Backend>>(backend).onChanged,
      isNull,
    );
    expect(tester.widget<ColorOsButton>(reset).onPressed, isNull);
    expect(tester.widget<ColorOsDropdown<String>>(profile).onChanged, isNull);
    await show(editable: true);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(value, portable.copyWith(modelsDir: ''));
    expect(reset, findsNothing);
    value = const Styles3Options(backend: Styles3Backend.standard);
    await show(editable: true);
    expect(
      tester.widget<ColorOsDropdown<Styles3Backend>>(backend).value,
      Styles3Backend.standard,
    );
    expect(profile, findsNothing);
    value = portable.copyWith(modelProfile: 'studio');
    await show(editable: true);
    expect(tester.widget<ColorOsDropdown<String>>(profile).value, 'studio');
    expect(find.text(portable.modelsDir), findsOneWidget);
  });

  final root = Platform.environment['XDREMUX_PORTABLE_MEDIA_ROOT'];
  final models = Platform.environment['XDREMUX_PORTABLE_MODELS_DIR'];
  test(
    'real Portable profiles verify and drive the production Rust adapter',
    () async {
      final source = '$root/samples/portraits-20260902/IMG_2929.HEIC';
      final options = Styles3Options(
        backend: Styles3Backend.portable,
        modelsDir: models!,
      );
      final report = XdRemuxFFI.verifyStyles3Models(options);
      expect(report['success'], isTrue, reason: report.toString());
      expect(report['missingStylesRoles'], isEmpty);
      final temp = await Directory.systemTemp.createTemp('portable-flutter-');
      addTearDown(() => temp.delete(recursive: true));
      final dest = File('${temp.path}/result.heic');
      final config = ConversionConfig(
        outputMode: OutputMode.apple,
        applePhotographicStyles3: true,
        styles3Options: options,
      );
      final layers = RequestedLayers.of(config);
      expect(layers.planOf(source)['convertible'], isTrue);
      final adapter = RustConversionBackend();
      Future<BackendConversionResult> convert(Styles3Options selection) =>
          adapter.convert(
            ConversionRequest(
              id: 'portable',
              backend: ConversionBackend.rust,
              inputPath: source,
              outputPath: dest.path,
              oppoCompat: 0,
              oppoCameraTail: 0,
              outputMode: OutputMode.apple,
              applePhotographicStyles3: true,
              styles3Options: selection,
            ),
          );
      final result = await convert(options);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.styles3Inference, 'portable');
      expect(result.styles3PeopleCount, 1);
      final redo = layers.planOf(dest.path);
      expect(redo['convertible'], isTrue);
      expect(redo['requestSatisfied'], isFalse);
      final old = await dest.readAsBytes();
      final refusal = await convert(options.copyWith(modelsDir: temp.path));
      expect(refusal.success, isFalse);
      expect(refusal.errorMessage, contains('models.json'));
      expect(listEquals(await dest.readAsBytes(), old), isTrue);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: root == null || models == null,
  );
}
