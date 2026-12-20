import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/widgets/photo_details_section.dart';

void main() {
  testWidgets('Apple fields appear only for detected data', (tester) async {
    Future<void> show(Map<String, dynamic> fields) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PhotoDetailsContent(
              item: QueueItem(
                id: 'apple',
                inputPath: 'photo.heic',
                outputPath: 'out.heic',
              ),
              details: PhotoDetailsModel.fromJson({
                'success': true,
                'make': 'Apple',
                ...fields,
              }),
              fileSizeMb: '2.0',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await show({});
    final title = find.text('苹果私有数据');
    expect(find.byIcon(Icons.inventory_2_outlined), findsNothing);
    await show({
      'apple': {
        'version': 17,
        'aeStable': false,
        'colorTemperature': 5380,
        'hdrGain': 4.204855,
      },
      'applePhotographicStyles': true,
      'applePortrait': true,
    });
    await tester.scrollUntilVisible(
      title,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('5380 K'), findsOneWidget);
    expect(find.text('否'), findsOneWidget);
    expect(find.text('4.205'), findsOneWidget);
    expect(find.text('摄影风格数据'), findsOneWidget);
    expect(find.text('人像数据'), findsOneWidget);
    await show({});
    expect(title, findsNothing);
  });

  for (final title in [
    '拍摄参数 (EXIF)',
    'Shooting Parameters (EXIF)',
    '实况照片 (Live / Motion Photo)',
    'HDR 信息',
    'HDR Info',
  ]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('$title fits a narrow detail sheet at ${scale}x', (
        tester,
      ) async {
        // 320px viewport minus the detail sheet's 20px horizontal padding.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                child: Center(
                  child: SizedBox(
                    width: 280,
                    child: PhotoDetailsSection(
                      icon: Icons.info_outline,
                      title: title,
                      children: const [Text('Detail value')],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        expect(tester.takeException(), isNull);
        expect(find.text(title), findsOneWidget);
        expect(find.text('Detail value'), findsOneWidget);
        expect(find.byIcon(Icons.info_outline), findsOneWidget);
        expect(
          tester.getCenter(find.byIcon(Icons.info_outline)).dy,
          closeTo(tester.getCenter(find.text(title)).dy, 0.01),
        );
        final heading = tester.widget<Text>(find.text(title));
        expect(heading.maxLines, isNull);
        expect(heading.overflow, isNot(TextOverflow.ellipsis));
      });
    }
  }
}
