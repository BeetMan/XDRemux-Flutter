import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Source of the GPL-3.0-only distribution (see LICENSING.md).
const String sourceCodeUrl = 'https://github.com/BeetMan/XDRemux-Flutter';

const String _xdremuxLicenseAsset = 'assets/licenses/XDRemux-GPL-3.0.txt';
const String _x265LicenseAsset = 'assets/licenses/x265-GPL-2.0.txt';
const String _localSendLicenseAsset = 'assets/licenses/LocalSend-Apache-2.0.txt';

/// Adds the app's own license, the statically linked x265 core and the
/// vendored LocalSend transfer core to the [LicenseRegistry], next to the
/// Dart/Flutter package licenses Flutter collects on its own. Safe to call
/// more than once.
void registerAppLicenses() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
      const <String>['XDRemux'],
      await rootBundle.loadString(_xdremuxLicenseAsset),
    );
    yield LicenseEntryWithLineBreaks(
      const <String>['x265'],
      await rootBundle.loadString(_x265LicenseAsset),
    );
    yield LicenseEntryWithLineBreaks(
      const <String>['LocalSend'],
      await rootBundle.loadString(_localSendLicenseAsset),
    );
  });
}

bool _registered = false;

@visibleForTesting
void resetAppLicensesForTest() => _registered = false;

/// Text shown above the license list: the project license and where the
/// corresponding source lives.
String appLegalese({required bool english}) => english
    ? 'XDRemux is free software licensed under GPL-3.0-only. '
        'Source code, history and the licensing of upstream-derived code and '
        'third-party components: $sourceCodeUrl'
    : 'XDRemux 是自由软件，按 GPL-3.0-only 授权。源代码、历史版本说明，'
        '以及移植自上游的代码与第三方组件的许可：$sourceCodeUrl';

/// Package version and build number shown on the About page, for example
/// `1.5.0+43`. Both values come from the installed package metadata.
@visibleForTesting
String formatAppVersion(PackageInfo info) {
  final version = info.version.trim();
  final build = info.buildNumber.trim();
  if (build.isEmpty) return version;
  return '$version+$build';
}

Future<String?> _installedVersion() async {
  try {
    final info = await PackageInfo.fromPlatform();
    final label = formatAppVersion(info);
    return label.isEmpty ? null : label;
  } catch (_) {
    // The licenses remain usable even if platform metadata is unavailable.
    return null;
  }
}

/// Opens Flutter's license/About page with the app's legalese and the version
/// read from the installed package unless a caller supplies one.
Future<void> showAppLicenses(
  BuildContext context, {
  required bool english,
  String? version,
}) async {
  registerAppLicenses();
  final resolvedVersion = version ?? await _installedVersion();
  if (!context.mounted) return;
  showLicensePage(
    context: context,
    applicationName: 'XDRemux',
    applicationVersion: resolvedVersion,
    applicationLegalese: appLegalese(english: english),
  );
}
