import 'package:flutter/painting.dart';

/// Text roles inherit the platform font, color and accessibility scaling.
abstract final class ColorOsText {
  static const headline = TextStyle(
    fontSize: 22,
    fontWeight: FontWeight.w600,
    height: 1.32,
    letterSpacing: -0.2,
  );
  static const sectionTitle = TextStyle(
    fontSize: 18,
    fontWeight: FontWeight.w600,
    height: 1.34,
    letterSpacing: 0,
  );
  static const rowTitle = TextStyle(
    fontSize: 16,
    fontWeight: FontWeight.w500,
    height: 1.36,
    letterSpacing: 0,
  );
  static const body = TextStyle(fontSize: 14, height: 1.44, letterSpacing: 0);
  static const caption = TextStyle(
    fontSize: 13,
    height: 1.38,
    letterSpacing: 0,
  );
  static const counterFeatures = [FontFeature.tabularFigures()];

  static final _numberUnitSpace = RegExp(
    r'(?<=\d) +(?=[KMGT]?B(?:/s)?(?![A-Za-z0-9]))',
  );
  static const _han = r'[\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF]';
  static final _boundary = RegExp(
    '(?<=$_han)(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])(?=$_han)',
  );

  /// Display labels only. Keep file names, paths and copied metadata verbatim.
  static String formatMixedText(String label) =>
      label.replaceAll(_numberUnitSpace, '\u00a0').replaceAll(_boundary, ' ');
}
