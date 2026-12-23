import '../ffi/xdremux_ffi.dart';
import 'background_ffi.dart';
import 'xdremux_service.dart';

/// What the organize page needs for one scanned photo, read off the UI
/// isolate.
class OrganizeScanResult {
  const OrganizeScanResult({
    required this.classification,
    required this.livePhotoMovPath,
  });

  /// [XdRemuxService.classify] fields, or null when classification threw (the
  /// page marks such a photo `unreadable-image`, as it always has).
  final Map<String, dynamic>? classification;

  /// The same-basename MOV, when its content identifiers match the photo's
  /// (a validated Apple Live Photo pair); otherwise null.
  final String? livePhotoMovPath;
}

/// Classifies one photo for the organize page, and validates its
/// same-basename MOV as a Live Photo pair, on a background isolate.
///
/// Both FFI calls read the whole file: ~12 ms to classify a 10 MB OPPO HEIC
/// on an M-series Mac, several times that on a phone. On the root isolate a
/// folder of hundreds or thousands of photos froze the UI for many seconds.
class OrganizeScanProbe {
  OrganizeScanProbe._();

  /// Candidates from the same directory come first. Only a matching
  /// content identifier can turn a still into a Live Photo.
  static Future<OrganizeScanResult> run(
    String path, {
    List<String> movies = const [],
  }) async {
    try {
      return await _probeInBackground(path, movies);
    } catch (_) {
      try {
        final movie = await BackgroundFfi.run(
          () => _match(path, movies),
          label: 'organize-pair',
        );
        return OrganizeScanResult(
          classification: null,
          livePhotoMovPath: movie,
        );
      } catch (_) {
        return const OrganizeScanResult(
          classification: null,
          livePhotoMovPath: null,
        );
      }
    }
  }

  static String? _match(String path, List<String> movies) {
    for (final movie in movies) {
      if (XdRemuxFFI.livePhotoPairValid(path, movie)) return movie;
    }
    return null;
  }

  static OrganizeScanResult probeSync(
    String path, {
    List<String> movies = const [],
  }) => OrganizeScanResult(
    classification: XdRemuxService.classifySync(path),
    livePhotoMovPath: _match(path, movies),
  );

  static Future<OrganizeScanResult> _probeInBackground(
    String path,
    List<String> movies,
  ) => BackgroundFfi.run(
    () => probeSync(path, movies: movies),
    label: 'organize-scan',
  );
}
