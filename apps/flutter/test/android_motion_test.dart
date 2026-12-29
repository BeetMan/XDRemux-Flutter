import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/ffi/xdremux_ffi.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/checkpoint_model.dart';
import 'package:xdremux/services/checkpoint_service.dart';
import 'package:xdremux/services/output_export_service.dart';
import 'package:xdremux/services/photo_execution.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/widgets/photo_output_summary.dart';

const _xiaomi = AndroidMotionOptions(target: AndroidMotionTarget.xiaomi);
const _heic = AndroidMotionReceipt(
  request: _xiaomi,
  effectiveTarget: AndroidMotionTarget.standard,
  container: MotionFormat.heic,
  lossy: false,
  omittedResources: ['samsungSEF'],
);

QueueItem _item(String input) => QueueItem(
  id: input,
  inputPath: input,
  outputPath: '',
  motionPhoto: const MotionPhotoSummary(
    kind: 'androidHeifMotionPhotoV1',
    stillBytes: 100,
    videoBytes: 200,
    streamCount: 1,
  ),
)..androidMotionPlan = _heic;

void main() {
  late Directory temp;
  late ConversionConfig config;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('xdremux-android-motion-');
    config = ConversionConfig(
      motionPhotoDefaultMode: MotionPhotoMode.android,
      androidMotion: _xiaomi,
      outputMode: OutputMode.apple,
      applePhotographicStyles3: true,
      applePortrait: true,
      livePhotoBundle: true,
      outputDirectory: temp.path,
    );
  });
  tearDown(() => temp.deleteSync(recursive: true));

  test(
    'global motion settings round-trip without saving either permission',
    () async {
      SharedPreferences.setMockInitialValues({});
      config.androidMotion = const AndroidMotionOptions(
        target: AndroidMotionTarget.honor,
        format: MotionFormat.jpeg,
      );
      await XdRemuxService.saveConfig(config);
      final stored = await XdRemuxService.loadConfig();
      final restored = ConversionConfig.fromJson(stored.toJson());
      expect(restored.motionPhotoDefaultMode, MotionPhotoMode.android);
      expect(restored.androidMotion.toJson(), config.androidMotion.toJson());
      expect(restored.toJson(), isNot(contains('allowLossy')));
      expect(restored.toJson(), isNot(contains('allowMotionFallback')));
      expect(restored.androidMotion.target, AndroidMotionTarget.honor);
      expect(
        ConversionConfig.fromJson({}).motionPhotoDefaultMode,
        MotionPhotoMode.livePhotoPair,
      );
    },
  );

  test(
    'only embedded photos use the Android policy and require an exact plan',
    () {
      final file = File('${temp.path}/A.heic')..writeAsStringSync('input');
      final item = _item(file.path);
      final plan = buildPhotoItemPlan(item, config);
      expect(plan.blockers, isEmpty);
      expect(plan.resolution.allowsAppleEditing, isFalse);
      expect(plan.effectiveConfig.applePhotographicStyles3, isFalse);
      expect(plan.artifacts.single.path, '${temp.path}/A_MP.heic');
      final description = describePhotoOutput(item, plan);
      expect(description.summary, contains('Android'));
      expect(description.summary, isNot(contains('小米')));
      expect(description.detail, contains('Samsung SEF'));
      config.androidMotion = const AndroidMotionOptions(
        format: MotionFormat.jpeg,
      );
      final changed = buildPhotoItemPlan(item, config);
      expect(changed.resolution.androidMotionPlan, isNull);
      expect(changed.blockers, isNotEmpty);
      expect(changed.outputPath, endsWith('A_MP.jpg'));
      expect(
        plan.effectiveConfig.androidMotion.target,
        AndroidMotionTarget.xiaomi,
      );
      expect(plan.resolution.androidMotionPlan, _heic);
      item.motionPhoto = null;
      final still = buildPhotoItemPlan(item, config);
      expect(still.resolution.exportsAndroidMotionPhoto, isFalse);
      expect(still.resolution.allowsAppleEditing, isTrue);
      expect(still.outputPath, endsWith('A_iso.heic'));
      item.appleLiveMoviePath = '${temp.path}/A.mov';
      final pair = buildPhotoItemPlan(item, config);
      expect(pair.resolution.preservesAppleLivePhoto, isTrue);
      expect(pair.artifacts.any((a) => a.path.endsWith('.mov')), isTrue);
    },
  );

  test(
    'input, previous outputs, Live Photo packages and queue mates are protected',
    () {
      final source = File('${temp.path}/A_MP.heic')..writeAsStringSync('input');
      final previous = File('${temp.path}/A (2)_MP.heic')
        ..writeAsStringSync('old');
      final item = _item(source.path);
      expect(
        buildPhotoItemPlan(item, config).outputPath,
        '${temp.path}/A (3)_MP.heic',
      );
      final otherFile = File('${temp.path}/A.heic')
        ..writeAsStringSync('input 2');
      final other = _item(otherFile.path);
      final queue = buildPhotoQueuePlanSnapshot([item, other], config);
      for (final plan in queue.plans) {
        expect(
          plan.blockers.map((b) => b.kind),
          contains(PhotoPlanBlockKind.duplicateOutput),
        );
      }
      config.outputDirectory = '${temp.path}/A.pvt/subdir';
      expect(
        buildPhotoItemPlan(item, config).blockers.single.kind,
        PhotoPlanBlockKind.admissionBlocked,
      );
      expect(previous.readAsStringSync(), 'old');
      expect(source.readAsStringSync(), 'input');
    },
  );

  test(
    'a pending redo restores the single HEIC result separately from the JPEG request',
    () {
      final source = File('${temp.path}/A.heic')..writeAsStringSync('input');
      final output = File('${temp.path}/A_MP.heic')
        ..writeAsStringSync('published');
      final item = _item(source.path)
        ..status = QueueItemStatus.converted
        ..completedMotionPhotoMode = MotionPhotoMode.android
        ..completedAndroidMotion = _heic
        ..outputPath = output.path
        ..publishedOutputPaths.add(output.path)
        ..markTerminalForRedo()
        ..overrideMotionPhotoMode(
          MotionPhotoMode.android,
          androidMotion: const AndroidMotionOptions(
            target: AndroidMotionTarget.oppo,
            format: MotionFormat.jpeg,
          ),
        );
      final cp = CheckpointService.createItemsFromQueue([item]).single;
      final restored = CheckpointService.queueItemFromCheckpoint(
        CheckpointItem.fromJson(jsonDecode(jsonEncode(cp.toJson()))),
        config,
        fallbackId: 'A',
      );
      expect(restored.outputPath, endsWith('A_MP.jpg'));
      expect(restored.androidMotionOverride?.target, AndroidMotionTarget.oppo);
      expect(restored.completedAndroidMotion?.toJson(), _heic.toJson());
      expect(resultOutputPathFor(restored), output.path);
      expect(currentOutputFilePaths(restored), [output.path]);
      expect(hasLivePhotoOutput(restored), isFalse);
      final previous = describePhotoOutput(
        restored,
        buildPhotoItemPlan(restored, config),
        actualResult: true,
      );
      expect(previous.summary, contains('Android'));
      expect(previous.summary, contains('HEIC'));
      expect(previous.summary, isNot(contains('JPEG')));
      expect(previous.detail, contains('Samsung SEF'));
      restored.resetPhotoSettings();
      expect(restored.androidMotionOverride, isNull);
      expect(restored.hasCustomPhotoSettings, isFalse);
    },
  );

  test(
    'completed fallback is descriptive and grants no permission on resume',
    () {
      final source = File('${temp.path}/input.jpg')..writeAsStringSync('in');
      final output = File('${temp.path}/input_MP.jpg')
        ..writeAsStringSync('out');
      const options = AndroidMotionOptions(target: AndroidMotionTarget.honor);
      const receipt = AndroidMotionReceipt(
        request: options,
        effectiveTarget: AndroidMotionTarget.standard,
        container: MotionFormat.jpeg,
        lossy: false,
        layout: 'android-standard',
        requiresFallbackConfirmation: true,
        omittedResources: ['vivoExtInfo'],
      );
      final item = _item(source.path)
        ..overrideMotionPhotoMode(
          MotionPhotoMode.android,
          androidMotion: options,
        )
        ..status = QueueItemStatus.converted
        ..completedMotionPhotoMode = MotionPhotoMode.android
        ..completedAndroidMotion = receipt
        ..outputPath = output.path
        ..publishedOutputPaths.add(output.path);
      final json = jsonEncode(
        CheckpointService.createItemsFromQueue([item]).single.toJson(),
      );
      expect(json, isNot(contains('allowMotionFallback')));
      expect(json, isNot(contains('allowLossy')));
      final restored = CheckpointService.queueItemFromCheckpoint(
        CheckpointItem.fromJson(jsonDecode(json)),
        config,
        fallbackId: 'A',
      );
      expect(restored.androidMotionOverride?.target, AndroidMotionTarget.honor);
      expect(restored.completedAndroidMotion?.toJson(), receipt.toJson());
      expect(restored.completedAndroidMotion!.summary(), contains('→'));
      expect(restored.completedAndroidMotion!.detail, isNot(contains('HEIC')));
      expect(restored.androidMotionPlan, isNull);
    },
  );

  test('motion JPEG review separates HDR and SDR in a mixed batch', () {
    final text = motionJpegConfirmation(hdr: 13, sdr: 2);
    expect(text, contains('有损转换 15 张'));
    expect(text, contains('13 张转为双层 HDR JPEG'));
    expect(text, contains('2 张转为 8 位 SDR JPEG'));
    expect(motionJpegConfirmation(hdr: 0, sdr: 1), isNot(contains('双层')));
  });

  test('restored HDR and legacy SDR receipts describe the saved JPEG', () {
    const request = AndroidMotionOptions(format: MotionFormat.jpeg);
    final report = {
      'success': true,
      'lossy': true,
      'jpegQuality': 89,
      'container': 'jpeg',
      'motion': {
        'target': request.target.wire,
        'effectiveTarget': request.target.wire,
        'jpegGainMap': true,
        'omittedResources': ['samsungSEF'],
      },
    };
    final receipt = AndroidMotionReceipt.read(report, request)!;
    final json = receipt.toJson();
    final restored = AndroidMotionReceipt.fromJson(json);
    expect(restored.summary(), contains('HDR · 质量 89'));
    expect(restored.detail, contains('保留增益图'));
    expect(restored.detail, contains('Samsung SEF'));
    final legacy = AndroidMotionReceipt.fromJson(json..remove('jpegGainMap'));
    expect(legacy.summary(), contains('SDR · 质量 89'));
    expect(legacy.detail, contains('不含 HDR 增益图'));
  });

  final fixtures = Platform.environment['XDREMUX_ANDROID_MOTION_FIXTURES'];
  test('FFI respects album and container for all vendor Motion Photos', () {
    final files = Directory(fixtures!)
        .listSync(recursive: true)
        .whereType<File>()
        .where(
          (f) =>
              RegExp(r'\.(jpg|heic)$').hasMatch(f.path) &&
              !f.path.contains('-duplicate-'),
        );
    expect(files, hasLength(12));
    for (final file in files) {
      final heic = file.path.endsWith('.heic');
      for (final target in AndroidMotionTarget.values) {
        final request = AndroidMotionOptions(target: target);
        final fallback =
            target == AndroidMotionTarget.huawei ||
            target == AndroidMotionTarget.honor;
        final plan = XdRemuxFFI.planOutput(
          file.path,
          outputMode: 'oppo',
          oppoCompatibility: 'off',
          oppoCameraTail: 'off',
          androidMotion: request,
          allowMotionFallback: fallback,
        );
        final receipt = AndroidMotionReceipt.read(plan, request);
        expect(receipt, isNotNull, reason: '${file.path} $plan');
        expect(
          receipt!.effectiveTarget,
          fallback || (heic && target != AndroidMotionTarget.samsung)
              ? AndroidMotionTarget.standard
              : target,
        );
        expect(receipt.lossy, isFalse);
        expect(receipt.requiresFallbackConfirmation, fallback);
        expect(receipt.layout, isNotNull);
        if (target == AndroidMotionTarget.vivo && !heic) {
          final native = file.parent.uri.pathSegments.contains('vivo');
          expect(receipt.layout, native ? 'vivo-original' : 'vivo-combined');
          expect(receipt.vivoImageTime == null, native);
        }
        expect(
          AndroidMotionReceipt.fromJson(receipt.toJson()).toJson(),
          receipt.toJson(),
        );
        final output =
            '${temp.path}/${target.name}-${plan["output"]["fileName"]}';
        final result = XdRemuxFFI.convertPipeline(
          file.path,
          output,
          outputMode: 'oppo',
          oppoCompatibility: 'off',
          oppoCameraTail: 'off',
          androidMotion: request,
          allowMotionFallback: receipt.requiresFallbackConfirmation,
        );
        expect(
          AndroidMotionReceipt.read(result, request)?.toJson(),
          receipt.toJson(),
          reason: '$output $result',
        );
        final reread = XdRemuxFFI.motionPhotoInspect(output);
        expect(reread['isMotionPhoto'], isTrue);
        expect(
          reread['presentationTimestampUs'],
          plan['motion']['presentationTimestampUs'],
        );
      }
      final incompatible = AndroidMotionOptions(
        format: heic ? MotionFormat.jpeg : MotionFormat.heic,
      );
      final refused = XdRemuxFFI.planOutput(
        file.path,
        outputMode: 'oppo',
        oppoCompatibility: 'off',
        oppoCameraTail: 'off',
        androidMotion: incompatible,
      );
      expect(refused['convertible'], isFalse);
      expect(AndroidMotionReceipt.read(refused, incompatible), isNull);
    }
  }, skip: fixtures == null);
}
