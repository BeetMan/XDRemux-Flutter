/// Xiaomi private photo data shown beside the OPPO block.
library;

import '../l10n/l10n.dart';

/// One line of the Xiaomi section.
class XiaomiDetailRow {
  final String label;
  final String value;

  const XiaomiDetailRow(this.label, this.value);
}

/// The `xiaomi` object of `xdremux_inspect_photo_details`.
///
/// Rust reports only fields checked on MIX Flip 2 originals. Opaque blobs
/// are a name and a length. A missing key means that field was not present.
class XiaomiPrivateDetails {
  final Map<String, dynamic> _json;

  const XiaomiPrivateDetails._(this._json);

  /// `null` when the report has no `xiaomi` object.
  static XiaomiPrivateDetails? fromJson(Object? json) {
    if (json is! Map) return null;
    return XiaomiPrivateDetails._(Map<String, dynamic>.from(json));
  }

  Map<String, dynamic>? _object(String key) {
    final value = _json[key];
    return value is Map ? Map<String, dynamic>.from(value) : null;
  }

  String _onOff(bool on) => on ? t('开', 'On') : t('关', 'Off');

  String _size(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  /// Lines in display order. Empty only when the object has nothing to show.
  List<XiaomiDetailRow> rows() {
    final rows = <XiaomiDetailRow>[];
    final watermark = _object('watermark');
    final device = watermark?['device'];
    if (device is String && device.isNotEmpty) {
      rows.add(XiaomiDetailRow(t('水印机型', 'Watermark device'), device));
    }
    final logo = watermark?['logo'];
    if (logo is String && logo.isNotEmpty) {
      rows.add(XiaomiDetailRow(t('水印标志', 'Watermark logo'), logo));
    }
    final switches = watermark?['switches'];
    if (switches is List && switches.isNotEmpty) {
      final parts = <String>[];
      for (final item in switches) {
        if (item is Map && item['name'] is String && item['on'] is bool) {
          parts.add('${item['name']} ${_onOff(item['on'] as bool)}');
        }
      }
      if (parts.isNotEmpty) {
        rows.add(XiaomiDetailRow(t('水印开关', 'Watermark switches'), parts.join('\n')));
      }
    }
    final madrid = _object('madrid');
    if (madrid != null && madrid['width'] is num && madrid['height'] is num) {
      rows.add(XiaomiDetailRow(
        'madrid_image',
        '${madrid['width']} × ${madrid['height']}',
      ));
      final flags = <String>[];
      if (madrid['location'] is bool) {
        flags.add('location_enabled ${_onOff(madrid['location'] as bool)}');
      }
      if (madrid['time'] is bool) {
        flags.add('time_enabled ${_onOff(madrid['time'] as bool)}');
      }
      if (madrid['dark'] is bool) {
        flags.add('dark ${_onOff(madrid['dark'] as bool)}');
      }
      if (flags.isNotEmpty) {
        rows.add(XiaomiDetailRow(t('madrid 开关', 'madrid switches'), flags.join('\n')));
      }
    }
    if (_json['user'] == true) {
      rows.add(XiaomiDetailRow('User', t('有', 'Present')));
    }
    final entries = _json['entries'];
    if (entries is List) {
      for (final entry in entries) {
        if (entry is Map && entry['name'] is String) {
          final length = (entry['length'] as num?)?.toInt() ?? 0;
          rows.add(XiaomiDetailRow(entry['name'] as String, _size(length)));
        }
      }
    }
    return rows;
  }

  String toClipboardText() =>
      rows().map((row) => '${row.label}: ${row.value}').join('\n');
}
