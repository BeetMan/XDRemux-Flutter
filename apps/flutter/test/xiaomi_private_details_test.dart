import 'package:flutter_test/flutter_test.dart';
import 'package:xdremux/models/xiaomi_private_details.dart';

void main() {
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
    })!
        .rows();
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
    })!
        .rows();
    expect(rows.map((row) => '${row.label}=${row.value}'), ['MakerNote=88 B']);
  });

  test('missing object is omitted', () {
    expect(XiaomiPrivateDetails.fromJson(null), isNull);
  });
}
