import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/main.dart';
import 'package:xdremux/models/app_models.dart';
import 'package:xdremux/models/xiaomi_private_details.dart';

void main() {
  testWidgets('Xiaomi private data opens expanded and can be collapsed', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PhotoDetailsContent(
            item: QueueItem(
              id: 'xiaomi',
              inputPath: '/missing/photo.heic',
              outputPath: '/missing/photo_iso.heic',
            ),
            details: PhotoDetailsModel(
              success: true,
              xiaomi: XiaomiPrivateDetails.fromJson({
                'watermark': {'device': 'MIX Flip 2'},
              }),
            ),
            fileSizeMb: '1.0',
          ),
        ),
      ),
    );
    final headingX = tester.getTopLeft(find.text('拍摄参数 (EXIF)')).dx;
    final title = find.text('小米私有数据');
    await tester.scrollUntilVisible(
      title,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title).dx, headingX);
    expect(find.text('MIX Flip 2'), findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('MIX Flip 2'), findsNothing);
  });

  test('jpeg watermark fields and opaque lengths', () {
    final rows = XiaomiPrivateDetails.fromJson({
      'watermark': {
        'device': 'MIX Flip 2',
        'logo': 'XIAOMI',
        'switches': [
          {'name': 'time_switch', 'on': true},
          {'name': 'mi_logo_switch', 'on': false},
        ],
      },
      'madrid': {
        'width': 3072,
        'height': 4096,
        'location': false,
        'time': false,
        'dark': false,
      },
      'makerNote': {'length': 88},
      'entries': [
        {'name': 'MakerNote', 'length': 88},
        {'name': 'ALGO_COMMON', 'length': 21518},
      ],
    })!.rows();
    expect(rows.map((row) => row.label), [
      '水印机型',
      '水印标志',
      '水印开关',
      'madrid_image',
      'madrid 开关',
      'MakerNote',
      'ALGO_COMMON',
    ]);
    expect(rows[0].value, 'MIX Flip 2');
    expect(rows[3].value, '3072 × 4096');
    expect(rows[5].value, '88 B');
  });

  test('heif without watermark is maker note only', () {
    final rows = XiaomiPrivateDetails.fromJson({
      'makerNote': {'length': 88},
      'entries': [
        {'name': 'MakerNote', 'length': 88},
      ],
    })!.rows();
    expect(rows.map((row) => '${row.label}=${row.value}'), ['MakerNote=88 B']);
  });

  test('missing object is omitted', () {
    expect(XiaomiPrivateDetails.fromJson(null), isNull);
  });
}
