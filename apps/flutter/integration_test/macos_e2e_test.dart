import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/l10n/l10n.dart';
import 'package:xdremux/services/xdremux_service.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';

import 'support/isolated_path_provider.dart';

/// macOS end-to-end smoke: real app launch, real ingestion through the native
/// drop MethodChannel, per-card Motion Photo policy, real conversion via the
/// Rust FFI, output validation, and a bilingual settings switch.
///
/// The two originals, outputs and saved preferences stay in the test profile.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final repoRoot =
      Platform.environment['XDREMUX_PLAYGROUND'] ?? '/Volumes/MacData/XDRemux';

  testWidgets('macOS e2e: drop, convert, verify, bilingual switch', (
    tester,
  ) async {
    final dir = await Directory.systemTemp.createTemp('xdremux-macos-it-');
    final workDir = dir.path;
    PathProviderPlatform.instance = IsolatedPathProvider(
      supportPath: workDir,
      temporaryPath: '$workDir/cache',
    );
    SharedPreferences.setMockInitialValues({
      'language': 'chinese',
      'outputDirectory': workDir,
      'skipExisting': false,
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await dir.delete(recursive: true);
    });
    final heicIn = '$workDir/photo1.heic';
    final motionIn = '$workDir/motion1.jpg';
    await File(
      '$repoRoot/test-media/sources/oppo-camera-heic/IMG20260807131731.heic',
    ).copy(heicIn);
    await File(
      '$repoRoot/test-media/sources/oppo-motion-photos/标准 1x.jpg',
    ).copy(motionIn);

    await tester.pumpWidget(const XdRemuxApp());
    await tester.pump();
    // Let _initAsync (loadConfig + capability probe) finish in real time.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 3)),
    );
    await tester.pump();
    expect(find.textContaining('XDRemux'), findsWidgets);
    expect(find.byKey(const Key('library-import')), findsOneWidget);
    final home = tester.state<HomePageState>(find.byType(HomePage));

    // Simulate the native window dropping files: the app registered a handler
    // on 'xdremux/drop'; deliver the platform message as if from macOS.
    final dropCall = const StandardMethodCodec().encodeMethodCall(
      MethodCall('onFilesDropped', [heicIn, motionIn]),
    );
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'xdremux/drop',
      dropCall,
      (_) {},
    );
    // Ingestion is async: classify + skipExisting + motion inspect per file.
    // Poll (runAsync waits real time; pump renders) until the queue appears.
    var queued = false;
    for (var i = 0; i < 20 && !queued; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 1)),
      );
      await tester.pump();
      queued = home.canEditQueue && home.queueItems.length == 2;
    }
    expect(queued, isTrue, reason: 'files were not ingested into the queue');
    expect(find.byKey(const Key('library-count')), findsOneWidget);
    expect(find.text('photo1.heic'), findsOneWidget);
    expect(find.text('motion1.jpg'), findsOneWidget);

    // Only motion1.jpg is a Motion Photo; the plain HEIC has no policy menu.
    final menus = find.byType(ColorOsDropdown<MotionPhotoMode>);
    expect(menus, findsOneWidget);
    await tester.tap(menus.first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey(MotionPhotoMode.stillAndVideo)));
    await tester.pumpAndSettle();

    final motion = home.queueItems.singleWhere(
      (item) => item.fileName == 'motion1.jpg',
    );
    expect(motion.motionPhotoMode, MotionPhotoMode.stillAndVideo);

    // Start the batch.
    await tester.tap(find.byKey(const Key('batch-primary')));
    await tester.pump();

    for (var i = 0; i < 90 && home.lastCompletedRound == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(seconds: 1)),
      );
      await tester.pump();
    }
    expect(home.lastCompletedRound?.stats.converted, 2);
    expect(
      motion.publishedOutputPaths
          .where((path) => path.endsWith('.mp4'))
          .map((path) => File(path).existsSync()),
      [true],
    );
    for (final item in home.queueItems) {
      expect(item.status, QueueItemStatus.converted, reason: item.errorMessage);
      expect(await XdRemuxService.verifyOutput(item.outputPath), isTrue);
    }

    // Bilingual: switch to English through the settings sheet UI.
    await tester.tap(find.byKey(const Key('library-defaults')));
    await tester.pumpAndSettle();
    expect(
      find.text(t('默认转换设置', 'Default conversion settings')),
      findsOneWidget,
    );

    await tester.tap(find.byType(ColorOsDropdown<AppLanguage>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').last);
    await tester.pumpAndSettle();

    // After selecting English the global language flips and the sheet follows.
    expect(uiLanguage, AppLanguage.english);
    expect(find.text('Default conversion settings'), findsOneWidget);
    final general = find.byKey(const Key('settings-general'));
    if (tester.any(general)) {
      expect(
        find.descendant(of: general, matching: find.text('General')),
        findsOneWidget,
      );
    } else {
      expect(find.text('General'), findsOneWidget);
    }

    await tester.tap(find.byIcon(Icons.close).last);
    await tester.pumpAndSettle();
    expect(find.text('2 photos'), findsOneWidget);
    expect(find.byKey(const Key('batch-primary')), findsNothing);
    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    expect(find.text('Clear completed'), findsOneWidget);
  });
}
