import 'package:xdremux/l10n/l10n.dart';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/ui/primitives/coloros_dropdown.dart';

import 'photo_details_widget_test.dart'
    show detailsItem, detailsConfig, FakePhotoDetailsHost, pumpDetails;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('xdremux-details-widget-');
  });
  tearDown(() async {
    if (temp.existsSync()) await temp.delete(recursive: true);
  });

  for (final lang in AppLanguage.values)
    for (final w in [320, 390, 480, 639, 640, 1024])
      for (final scale in [1, 2])
        for (final done in [false, true]) {
          testWidgets('${lang.name} width=$w scale=$scale done=$done', (
            tester,
          ) async {
            setUiLanguage(lang);
            addTearDown(() => setUiLanguage(AppLanguage.chinese));
            final item = detailsItem(
              temp,
              id: 'IMG_2026121812345678999',
              appleLivePair: true,
            );
            File(item.appleLiveMoviePath!).writeAsStringSync('mov');
            if (done) {
              item.outputPath = '${temp.path}/IMG_2026121812345678999_MP.jpg';
              item.status = QueueItemStatus.converted;
              item.completedAppleLivePhotoMode = AppleLivePhotoMode.googleJpeg;
              item.completedTarget = OutputTarget.hdrJpeg;
              item.publishedOutputPaths.add(item.outputPath);
            }
            final host = FakePhotoDetailsHost(
              item,
              detailsConfig(OutputTarget.hdrJpeg)
                ..outputDirectory = '${temp.path}/out',
              fallbackDir: '${temp.path}/out',
            );
            await pumpDetails(
              tester,
              host,
              size: Size(w.toDouble(), w == 320 ? 640 : 800),
              textScale: scale.toDouble(),
            );
            expect(tester.takeException(), isNull);
          });
        }

  testWidgets('large-font narrow dropdowns open and apply complete choices', (
    tester,
  ) async {
    setUiLanguage(AppLanguage.english);
    addTearDown(() => setUiLanguage(AppLanguage.chinese));
    final item = detailsItem(
      temp,
      id: 'IMG_2026121812345678999',
      appleLivePair: true,
    );
    File(item.appleLiveMoviePath!).writeAsStringSync('mov');
    final host = FakePhotoDetailsHost(
      item,
      detailsConfig(OutputTarget.hdrJpeg)..outputDirectory = '${temp.path}/out',
      fallbackDir: '${temp.path}/out',
    );
    await pumpDetails(tester, host, size: const Size(390, 800), textScale: 2);

    void expectFullLabel(Finder field, String label) {
      final selected = find.descendant(of: field, matching: find.text(label));
      final paragraph = tester.renderObject<RenderParagraph>(selected);
      expect(paragraph.didExceedMaxLines, isFalse, reason: label);
    }

    final targetDropdown = find.byType(ColorOsDropdown<OutputTarget>);
    await tester.ensureVisible(targetDropdown);
    await tester.pumpAndSettle();
    await tester.tap(targetDropdown);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text(OutputTarget.oppoHeic.appTitle), findsWidgets);
    await tester.tap(find.text(OutputTarget.oppoHeic.appTitle).last);
    await tester.pumpAndSettle();
    expect(item.photoOptions?.outputTarget, OutputTarget.oppoHeic);
    expectFullLabel(targetDropdown, OutputTarget.oppoHeic.appTitle);
    expect(tester.takeException(), isNull);

    final modeDropdown = find.byType(ColorOsDropdown<String>);
    await tester.ensureVisible(modeDropdown);
    await tester.pumpAndSettle();
    await tester.tap(modeDropdown);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final googleJpeg = t('Google 动态照片 JPEG', 'Google Motion Photo JPEG');
    expect(find.text(googleJpeg), findsWidgets);
    await tester.tap(find.text(googleJpeg).last);
    await tester.pumpAndSettle();
    expectFullLabel(modeDropdown, googleJpeg);
    expect(
      item.appleLivePhotoModeOverride,
      AppleLivePhotoModeSelection.googleJpeg,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('large-font narrow primary action stays visible and runs', (
    tester,
  ) async {
    setUiLanguage(AppLanguage.english);
    addTearDown(() => setUiLanguage(AppLanguage.chinese));
    final item = detailsItem(
      temp,
      id: 'IMG_2026121812345678999',
      appleLivePair: true,
    );
    File(item.appleLiveMoviePath!).writeAsStringSync('mov');
    final host = FakePhotoDetailsHost(
      item,
      detailsConfig(OutputTarget.hdrJpeg)..outputDirectory = '${temp.path}/out',
      fallbackDir: '${temp.path}/out',
    );
    await pumpDetails(tester, host, size: const Size(320, 640), textScale: 2);

    final label = find.text(t('转换这张', 'Convert this photo'));
    expect(label, findsOneWidget);
    final actionRect = tester.getRect(label);
    expect(actionRect.bottom, lessThanOrEqualTo(640));
    expect(actionRect.right, lessThanOrEqualTo(320));
    await tester.tap(label);
    await tester.pumpAndSettle();
    expect(host.convertedIds, [item.id]);
    expect(tester.takeException(), isNull);
  });
}
