// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/ui/primitives/coloros_group_card.dart';
import 'package:xdremux/ui/primitives/smooth_rounded_border.dart';
import 'package:xdremux/ui/theme/coloros_text.dart';
import 'package:xdremux/ui/theme/coloros_theme.dart';
import 'package:xdremux/widgets/photo_details_content.dart'
    show photoDetailsClipboardText;

void main() {
  test('mixed labels preserve punctuation and keep units with values', () {
    const formatted = '从 OPPO 导入 3 张「HDR」照片，速度 25.4\u00a0MB/s';
    expect(
      ColorOsText.formatMixedText('从OPPO导入3张「HDR」照片，速度 25.4 MB/s'),
      formatted,
    );
    expect(ColorOsText.formatMixedText(formatted), formatted);
    expect(
      ColorOsText.formatMixedText('10 MBps, HEIC + JPEG'),
      '10 MBps, HEIC + JPEG',
    );
  });

  test('card outlines clip corners and preserve the selected stroke inset', () {
    const shape = SmoothRoundedBorder.card(side: BorderSide(width: 2));
    const bounds = Rect.fromLTWH(10, 20, 300, 96);
    final outline = shape.getOuterPath(bounds);
    expect(outline.contains(bounds.topLeft), isFalse);
    expect(outline.contains(bounds.center), isTrue);
    final inner = shape.getInnerPath(bounds);
    for (final edge in [
      bounds.centerLeft,
      bounds.centerRight,
      bounds.topCenter,
      bounds.bottomCenter,
    ]) {
      final inward = (bounds.center - edge) / (bounds.center - edge).distance;
      expect(outline.contains(edge - inward), isFalse);
      expect(outline.contains(edge + inward), isTrue);
      expect(inner.contains(edge + inward), isFalse);
      expect(inner.contains(edge + inward * 3), isTrue);
    }
  });

  test('platform fonts survive theme construction and colors interpolate', () {
    final theme = colorOsTheme(Brightness.light, fontFamily: 'Microsoft YaHei');
    expect(theme.textTheme.titleMedium!.fontFamily, 'Microsoft YaHei');
    final tokens = ColorOsTokens.of(theme);
    expect(tokens.copyWith(card: Colors.red).accent, tokens.accent);
    final halfway = tokens.lerp(ColorOsTokens.dark, 0.5);
    expect(halfway.card, Color.lerp(tokens.card, ColorOsTokens.dark.card, 0.5));
    expect(
      halfway.controls,
      Color.lerp(tokens.controls, ColorOsTokens.dark.controls, 0.5),
    );
  });

  testWidgets(
    'the running app follows system brightness and uses tabular counts',
    (tester) async {
      ReceiveSharingIntent.setMockValues(
        initialMedia: const [],
        mediaStream: const Stream.empty(),
      );
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await tester.pumpWidget(const XdRemuxApp());
      for (final brightness in [Brightness.light, Brightness.dark]) {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        await tester.pumpAndSettle();
        final theme = Theme.of(tester.element(find.byType(HomePage)));
        final tokens = brightness == Brightness.light
            ? ColorOsTokens.light
            : ColorOsTokens.dark;
        expect(theme.extension<ColorOsTokens>()?.accent, tokens.accent);
        expect(theme.scaffoldBackgroundColor, tokens.background);
        expect(theme.cardTheme.color, tokens.card);
        expect(theme.cardTheme.shape, isA<SmoothRoundedBorder>());
        expect(tester.widget<Text>(find.text('0/0')).style!.fontFeatures, [
          const FontFeature.tabularFigures(),
        ]);
      }
    },
  );

  testWidgets(
    'detail sizes stay together without rewriting file names or copied metadata',
    (tester) async {
      final item = QueueItem(
        id: 'photo',
        inputPath: '/原片1/上海HDR2.heic',
        outputPath: '/导出2/上海HDR2.jpg',
      );
      const details = PhotoDetailsModel(success: true);
      await tester.pumpWidget(
        MaterialApp(
          theme: colorOsTheme(Brightness.light),
          home: Scaffold(
            body: PhotoDetailsContent(
              item: item,
              details: details,
              fileSizeMb: '2.50',
            ),
          ),
        ),
      );
      expect(
        find.ancestor(
          of: find.text('上海HDR2.heic'),
          matching: find.byType(ColorOsGroupCard),
        ),
        findsOneWidget,
      );
      expect(find.text('上海HDR2.heic'), findsOneWidget);
      expect(find.text('2.50\u00a0MB'), findsOneWidget);
      final copied = photoDetailsClipboardText(item, details, '2.50');
      expect(copied, contains('2.50 MB'));
      expect(copied, contains(item.inputPath));
      expect(copied, contains(item.outputPath));
    },
  );
}
