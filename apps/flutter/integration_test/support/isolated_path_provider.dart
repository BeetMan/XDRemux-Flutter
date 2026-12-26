import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class IsolatedPathProvider extends PathProviderPlatform {
  IsolatedPathProvider({
    required this.supportPath,
    required this.temporaryPath,
  });

  final String supportPath;
  final String temporaryPath;

  @override
  Future<String?> getTemporaryPath() async => temporaryPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;

  @override
  Future<String?> getLibraryPath() async => supportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => supportPath;

  @override
  Future<String?> getApplicationCachePath() async => temporaryPath;
}
