import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';

import '../models/android_motion.dart';
import '../models/styles3_options.dart';

extension ToDartStringOrNull on ffi.Pointer<Utf8> {
  String? toDartStringOrNull() {
    if (this == ffi.nullptr) return null;
    return toDartString();
  }
}

/// Configuration passed to `xdremux_convert`.
///
/// Fields match the Rust `ConvertConfig`:
/// - `oppoCompat`: 0=off, 1=auto, 2=on, 3=tail, 4=iso,
///   5=iso-no-local, 6=iso-graph
/// - `oppoCameraTail`: 0=off through 9=preserve-no-hdr; 255=automatic
/// - `strictTmap`: 0x80 requests 4:4:4 UHDR gain maps. Legacy 0/1 use 4:2:0.
/// - `applePhotographicStyles`: 1 generates the native Rust Styles 2 graph;
///   2 generates or upgrades Styles 2 to Photographic Styles 3.
/// - `applePortrait`: generate the native Rust Apple Portrait graph
final class ConvertConfig extends ffi.Struct {
  @ffi.Uint8()
  external int oppoCompat;

  @ffi.Uint8()
  external int oppoCameraTail;

  @ffi.Uint8()
  external int strictTmap;

  @ffi.Uint8()
  external int applePhotographicStyles;

  @ffi.Uint8()
  external int applePortrait;
}

/// Opaque C struct returned by Rust. Must be freed with [freeResult].
final class ConversionResult extends ffi.Struct {
  @ffi.Bool()
  external bool success;

  external ffi.Pointer<Utf8> mode;

  external ffi.Pointer<Utf8> family;

  @ffi.Double()
  external double edrScale;

  @ffi.Double()
  external double gainMapMax;

  external ffi.Pointer<Utf8> errorMessage;
}

/// Capture-mode result returned by `xdremux_classify`.
/// Must be released with [freeClassificationResult].
final class ClassificationResult extends ffi.Struct {
  external ffi.Pointer<Utf8> modeKey;

  external ffi.Pointer<Utf8> folderName;

  external ffi.Pointer<Utf8> status;

  external ffi.Pointer<Utf8> rawUserComment;

  @ffi.Bool()
  external bool hasTagFlags;

  @ffi.Uint64()
  external int tagFlags;

  @ffi.Uint64()
  external int unknownFlags;

  /// "lhdr" or "uhdr" (from the source container), or null if not ProXDR.
  external ffi.Pointer<Utf8> hdrKind;

  /// "x6" or "x7" family, or null when unknown.
  external ffi.Pointer<Utf8> family;
}

/// Result of thumbnail extraction. Must be freed with [freeThumbnail].
final class ThumbnailResult extends ffi.Struct {
  external ffi.Pointer<ffi.Uint8> data;

  @ffi.IntPtr()
  external int len;

  @ffi.Bool()
  external bool success;
}

/// Gain samples in display orientation. Only [rgba] owns native storage.
final class PreviewGainMap extends ffi.Struct {
  external ThumbnailResult rgba;

  @ffi.Uint32()
  external int width;
  @ffi.Uint32()
  external int height;
  @ffi.Array(3)
  external ffi.Array<ffi.Float> ratioMin;
  @ffi.Array(3)
  external ffi.Array<ffi.Float> ratioMax;
  @ffi.Array(3)
  external ffi.Array<ffi.Float> gamma;
  @ffi.Array(3)
  external ffi.Array<ffi.Float> epsilonSdr;
  @ffi.Array(3)
  external ffi.Array<ffi.Float> epsilonHdr;
  @ffi.Float()
  external double displaySdr;
  @ffi.Float()
  external double displayHdr;
  @ffi.Uint16()
  external int alternatePrimaries;
}

/// Result of `xdremux_prepare_tiles`. Must be freed with [freePrepared].
final class PreparedTilesResult extends ffi.Struct {
  @ffi.Bool()
  external bool success;

  external ffi.Pointer<ffi.Void> opaque;

  external ffi.Pointer<ffi.Uint8> tileData;

  @ffi.IntPtr()
  external int tileDataLen;

  @ffi.Uint32()
  external int tileW;

  @ffi.Uint32()
  external int tileH;

  @ffi.Uint32()
  external int tileCount;

  external ffi.Pointer<Utf8> errorMessage;
}

/// Low-level FFI bindings to the Rust core dynamic library.
class XdRemuxFFI {
  static ffi.DynamicLibrary get _lib {
    if (Platform.isAndroid) {
      return ffi.DynamicLibrary.open('libxdremux_core.so');
    } else if (_isOhos) {
      // OHOS (CPF-Flutter fork): the .so is packaged in entry/libs/arm64-v8a
      // and loaded by name like Android's jniLibs.
      return ffi.DynamicLibrary.open('libxdremux_core.so');
    } else if (Platform.isIOS) {
      return ffi.DynamicLibrary.process();
    } else if (Platform.isWindows) {
      return _openWindows();
    } else if (Platform.isLinux) {
      return _openLinux();
    } else {
      return _openMacOS();
    }
  }

  /// True on the CPF-Flutter OpenHarmony fork (dart:io reports "ohos").
  /// Platform.isOhos only exists in that fork's patched dart:io; on stock
  /// Flutter this getter does not exist, so probe via operatingSystem.
  static bool get _isOhos {
    try {
      return Platform.operatingSystem == 'ohos';
    } catch (_) {
      return false;
    }
  }

  /// On macOS, try the Frameworks directory inside the app bundle first,
  /// then fall back to the working directory (for flutter run standalone).
  static ffi.DynamicLibrary _openMacOS() {
    const name = 'libxdremux_core.dylib';
    // macOS dyld searches @rpath and @executable_path automatically.
    // The app has @executable_path/../Frameworks in LD_RUNPATH_SEARCH_PATHS,
    // and we also place the dylib next to the main binary.
    // Try each approach, catching and collecting errors for diagnostics.
    final attempts = <(String, dynamic)>[
      // 1. Just the bare name — let dyld search rpath + executable_path
      (name, null),
      // 2. Next to the executable
      ('${Platform.resolvedExecutable}/../$name', null),
      // 3. App bundle Frameworks
      ('${Platform.resolvedExecutable}/../../Frameworks/$name', null),
      // 4. Also try ../../../Frameworks (if resolvedExecutable is inside App.framework)
      ('${Platform.resolvedExecutable}/../../../Frameworks/$name', null),
      // 5. Cargo output relative to apps/flutter (used by flutter test / flutter run)
      ('../../target/release/$name', null),
      ('../../target/debug/$name', null),
    ];
    Object? lastError;
    for (final (path, _) in attempts) {
      try {
        return ffi.DynamicLibrary.open(path);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('Could not load $name. Last error: $lastError');
  }

  /// On Windows the DLL ships next to the executable (installed by CMake).
  /// For `flutter test` the working directory differs, so fall back to a few
  /// candidate locations rooted at the package / known build dirs.
  static ffi.DynamicLibrary _openWindows() {
    const name = 'xdremux_core.dll';
    try {
      return ffi.DynamicLibrary.open(name);
    } catch (_) {
      // fall through to resolved candidates
    }
    final candidates = <String>[
      // Built app layout
      'build/windows/x64/runner/Debug/$name',
      'build/windows/x64/runner/Release/$name',
      // Rust cargo output, relative to apps/flutter
      '../../../target/release/$name',
      '../../../target/debug/$name',
    ];
    for (final c in candidates) {
      try {
        return ffi.DynamicLibrary.open(c);
      } catch (_) {
        // try next
      }
    }
    throw StateError('Could not locate $name in cwd or known build dirs.');
  }

  /// On Linux the Rust core ships as `libxdremux_core.so`. The Flutter Linux
  /// bundle installs it into `<bundle>/lib` next to the executable (see
  /// `linux/CMakeLists.txt`); `flutter run` / `flutter test` may find it in the
  /// cargo target dir instead. `XDREMUX_LINUX_RUST_LIB` overrides the search.
  static ffi.DynamicLibrary _openLinux() {
    const name = 'libxdremux_core.so';
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[];

    final override = Platform.environment['XDREMUX_LINUX_RUST_LIB'];
    if (override != null && override.isNotEmpty) candidates.add(override);

    // Loader search path (LD_LIBRARY_PATH / rpath) by bare soname.
    candidates.add(name);
    // Built bundle layout: <bundle>/xdremux with libs in <bundle>/lib.
    candidates.add('$exeDir/lib/$name');
    candidates.add('$exeDir/$name');
    // `flutter run` keeps the cwd at apps/flutter; also cover explicit builds.
    candidates.add('build/linux/x64/debug/bundle/lib/$name');
    candidates.add('build/linux/x64/release/bundle/lib/$name');
    candidates.add('build/linux/arm64/debug/bundle/lib/$name');
    candidates.add('build/linux/arm64/release/bundle/lib/$name');
    // Cargo output, relative to apps/flutter.
    candidates.add('../../target/release/$name');
    candidates.add('../../target/debug/$name');
    // Cargo output, resolved from the bundle dir
    // (apps/flutter/build/linux/<arch>/<mode>/bundle -> repo root).
    candidates.add('$exeDir/../../../../../../../target/release/$name');
    candidates.add('$exeDir/../../../../../../../target/debug/$name');
    // Any locally built arch/mode bundle under the cwd.
    candidates.addAll(_linuxBundleLibs(name));

    Object? lastError;
    for (final path in candidates) {
      try {
        return ffi.DynamicLibrary.open(path);
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError(
      'Could not load $name on Linux. Tried: ${candidates.join(', ')}. '
      'Last error: $lastError',
    );
  }

  /// Enumerate `build/linux/<arch>/<mode>/bundle/lib/<name>` under the cwd so
  /// the loader also works for locally built bundles of another arch/mode.
  static List<String> _linuxBundleLibs(String name) {
    final result = <String>[];
    final root = Directory('build/linux');
    if (!root.existsSync()) return result;
    try {
      for (final arch in root.listSync(followLinks: false)) {
        if (arch is! Directory) continue;
        for (final mode in arch.listSync(followLinks: false)) {
          if (mode is! Directory) continue;
          result.add('${mode.path}/bundle/lib/$name');
        }
      }
    } catch (_) {
      // Best-effort fallback only; the explicit candidates above cover the
      // normal bundle and cargo layouts.
    }
    return result;
  }

  static final _version = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(),
      ffi.Pointer<Utf8> Function()>('xdremux_version');

  static final _freeString = _lib.lookupFunction<
      ffi.Void Function(ffi.Pointer<Utf8>),
      void Function(ffi.Pointer<Utf8>)>('xdremux_free_string');

  static final _diagnosePortrait = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>)>('xdremux_diagnose_portrait');

  static final _inspect = _lib.lookupFunction<
      ConversionResult Function(ffi.Pointer<Utf8>),
      ConversionResult Function(ffi.Pointer<Utf8>)>('xdremux_inspect');

  static final _huaweiInspect = _lib
      .lookupFunction<
        ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>),
        ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>)
      >('xdremux_huawei_inspect');

  static final _remuxHuaweiPortrait = _lib
      .lookupFunction<
        ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
        ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)
      >('xdremux_remux_huawei_portrait');

  static final _classify = _lib.lookupFunction<
      ClassificationResult Function(ffi.Pointer<Utf8>),
      ClassificationResult Function(ffi.Pointer<Utf8>)>('xdremux_classify');

  static final _convert = _lib.lookupFunction<
      ConversionResult Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>),
      ConversionResult Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>)>('xdremux_convert');

  static final _convertWithProgress = _lib.lookupFunction<
      ConversionResult Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>, ffi.Uint32),
      ConversionResult Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>, int)>('xdremux_convert_with_progress');

  static final _progressBegin = _lib.lookupFunction<
      ffi.Uint32 Function(),
      int Function()>('xdremux_progress_begin');

  static final _progressEnd = _lib.lookupFunction<
      ffi.Void Function(ffi.Uint32),
      void Function(int)>('xdremux_progress_end');

  static final _progressCancel = _lib.lookupFunction<
      ffi.Void Function(ffi.Uint32),
      void Function(int)>('xdremux_progress_cancel');

  static final _readProgressFor = _lib.lookupFunction<
      ffi.Void Function(ffi.Uint32, ffi.Pointer<ffi.Uint32>),
      void Function(int, ffi.Pointer<ffi.Uint32>)>('xdremux_read_progress_for');

  static final _verifyOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_output');

  static final _motionPhotoInspect = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>)>('xdremux_motion_photo_inspect');

  static final _motionPhotoSplit = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>('xdremux_motion_photo_split');

  static final _inspectPhotoDetails = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>)>('xdremux_inspect_photo_details');

  static final _livePhotoPairValid = _lib.lookupFunction<
      ffi.Uint8 Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      int Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>('xdremux_live_photo_pair_valid');

  static final _makeLivePhotoBundle = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
      )>('xdremux_make_live_photo_bundle');

  static final _publishLivePhotoPair = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint8,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        int,
      )>('xdremux_publish_live_photo_pair');

  static final _livePhotoBundleValid = _lib.lookupFunction<
      ffi.Uint8 Function(ffi.Pointer<Utf8>),
      int Function(ffi.Pointer<Utf8>)>('xdremux_live_photo_bundle_valid');

  static final _injectTextureStyles = _lib.lookupFunction<
      ffi.Uint8 Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Uint64),
      int Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>(
        'xdremux_inject_texture_styles',
      );

  static final _injectSemanticMattes = _lib.lookupFunction<
      ffi.Uint8 Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      int Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
        'xdremux_inject_semantic_mattes',
      );

  static final _convertPipeline = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint32,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        int,
      )>('xdremux_convert_pipeline');

  static final _modelsReport = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Bool),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, bool)>(
          'xdremux_models_report');

  static final _planOutput = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
          'xdremux_plan_output');

  static final _applyStyles3 = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint64,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        int,
      )>('xdremux_apply_styles3');

  static final _attachStyles = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Uint64),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int)>(
        'xdremux_attach_styles',
      );

  static final _attachStyleLayers = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint64,
        ffi.Uint32,
      ),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int, int)>(
        'xdremux_attach_style_layers',
      );

  static final _makeLivePhoto = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
      )>('xdremux_make_live_photo');

  static final _verifyStylesOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_styles_output');

  static final _verifyStyles3Output = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_styles3_output');

  static final _verifyPortraitOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_portrait_output');

  static final _verifyHuaweiPortraitOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_huawei_portrait_output');

  static final _verifyHdrJpegOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>)>('xdremux_verify_hdr_jpeg_output');

  static final _discoverAppleLiveMovie = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>)>(
    'xdremux_discover_apple_live_movie',
  );

  static final _verifyAppleLivePair = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
    'xdremux_verify_apple_live_pair',
  );

  static final _exportGoogleMotionPhotoWithQuality = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint8,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        int,
      )>('xdremux_export_google_motion_photo_with_quality');

  static final _verifyGoogleMotionPhotoOutput = _lib.lookupFunction<
      ffi.Bool Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>),
      bool Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>)>(
    'xdremux_verify_google_motion_photo_output',
  );

  static final _pairAppleLiveMovie = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        ffi.Uint8,
      ),
      ffi.Pointer<Utf8> Function(
        ffi.Pointer<Utf8>,
        ffi.Pointer<Utf8>,
        int,
      )>('xdremux_pair_apple_live_movie');

  static final _writebackReturnedPhoto = _lib.lookupFunction<
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
          ffi.Pointer<Utf8>, ffi.Uint8, ffi.Uint8),
      ffi.Pointer<Utf8> Function(ffi.Pointer<Utf8>, ffi.Pointer<Utf8>,
          ffi.Pointer<Utf8>, int, int)>('xdremux_writeback_returned_photo');

  static final _freeResult = _lib.lookupFunction<
      ffi.Void Function(ConversionResult),
      void Function(ConversionResult)>('xdremux_free_result');

  static final _freeClassificationResult = _lib.lookupFunction<
      ffi.Void Function(ClassificationResult),
      void Function(ClassificationResult)>('xdremux_free_classification_result');

  static final _readProgress = _lib.lookupFunction<
      ffi.Void Function(ffi.Pointer<ffi.Uint32>),
      void Function(ffi.Pointer<ffi.Uint32>)>('xdremux_read_progress');

  static final _extractThumbnail = _lib.lookupFunction<
      ThumbnailResult Function(ffi.Pointer<Utf8>),
      ThumbnailResult Function(ffi.Pointer<Utf8>)>('xdremux_extract_thumbnail');

  static final _freeThumbnail = _lib.lookupFunction<
      ffi.Void Function(ThumbnailResult),
      void Function(ThumbnailResult)>('xdremux_free_thumbnail');

  static final _previewGainMap = _lib.lookupFunction<
      PreviewGainMap Function(ffi.Pointer<Utf8>, ffi.Uint32, ffi.Uint32),
      PreviewGainMap Function(ffi.Pointer<Utf8>, int, int)>('xdremux_preview_gain_map');

  static final _prepareTiles = _lib.lookupFunction<
      PreparedTilesResult Function(ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>, ffi.Uint32),
      PreparedTilesResult Function(ffi.Pointer<Utf8>, ffi.Pointer<ConvertConfig>, int)>('xdremux_prepare_tiles');

  static final _freePrepared = _lib.lookupFunction<
      ffi.Void Function(PreparedTilesResult),
      void Function(PreparedTilesResult)>('xdremux_free_prepared');

  static final _assembleTiles = _lib.lookupFunction<
      ConversionResult Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Pointer<ffi.Uint8>>, ffi.Pointer<ffi.IntPtr>, ffi.IntPtr, ffi.Pointer<Utf8>, ffi.Uint32),
      ConversionResult Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Pointer<ffi.Uint8>>, ffi.Pointer<ffi.IntPtr>, int, ffi.Pointer<Utf8>, int)>('xdremux_assemble_tiles');

  static final _progressReport = _lib.lookupFunction<
      ffi.Void Function(ffi.Uint32, ffi.Uint32, ffi.Uint32),
      void Function(int, int, int)>('xdremux_progress_report');

  static final bool hasLibheif = () {
    try {
      final names = codecCapabilities()['heifDecoders'];
      return names is List && names.contains('libheif');
    } catch (_) {
      return false;
    }
  }();

  static Map<String, dynamic> codecCapabilities() {
    final read = _lib.lookupFunction<ffi.Pointer<Utf8> Function(),
        ffi.Pointer<Utf8> Function()>('xdremux_codec_capabilities');
    final result = read();
    if (result == ffi.nullptr) throw StateError('Empty capability report');
    try {
      return Map<String, dynamic>.from(jsonDecode(result.toDartString()) as Map);
    } finally {
      _freeString(result);
    }
  }

  /// Sets the core's process-wide HEVC encoder (a name from
  /// `codecCapabilities()['hevcEncoders']`; null restores the build default).
  /// Applies to every legacy convert entry point, Live Photo and writeback.
  /// Returns false, changing nothing, when the core lacks that encoder.
  static bool setHevcEncoder(String? name) {
    final select = _lib.lookupFunction<ffi.Bool Function(ffi.Pointer<Utf8>),
        bool Function(ffi.Pointer<Utf8>)>('xdremux_set_hevc_encoder');
    if (name == null) return select(ffi.nullptr);
    final ptr = name.toNativeUtf8();
    try {
      return select(ptr);
    } finally {
      malloc.free(ptr);
    }
  }

  /// Returns the Rust core version string.
  static String version() {
    final ptr = _version();
    try {
      return ptr.toDartString();
    } finally {
      _freeString(ptr);
    }
  }

  /// Read the portable Rust Apple Portrait depth diagnostic.
  static Map<String, dynamic> diagnosePortrait(String inputPath) {
    final input = inputPath.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _diagnosePortrait(input);
      if (ptr == ffi.nullptr) {
        return <String, dynamic>{
          'schema': 'xdremux-portrait-depth-diagnostic-v1',
          'available': false,
          'safeToTransform': false,
          'classification': 'diagnostic-error',
        };
      }
      final decoded = jsonDecode(ptr.toDartString());
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(input);
    }
    return <String, dynamic>{
      'schema': 'xdremux-portrait-depth-diagnostic-v1',
      'available': false,
      'safeToTransform': false,
      'classification': 'invalid-diagnostic-report',
    };
  }

  /// Inspect a ProXDR HEIC file. Returns the parsed mode/family/edr metadata.
  static ConversionResult inspect(String inputPath) {
    final input = inputPath.toNativeUtf8();
    try {
      return _inspect(input);
    } finally {
      calloc.free(input);
    }
  }

  /// Classify an image from its EXIF UserComment capture-mode flags.
  static ClassificationResult classify(String inputPath) {
    final input = inputPath.toNativeUtf8();
    try {
      return _classify(input);
    } finally {
      calloc.free(input);
    }
  }

  /// Convert a single file. Returns a [ConversionResult] that the caller must free.
  ///
  /// [oppoCompat] — 0=off, 1=auto, 2=on, 3=tail, 4=iso,
  /// 5=iso-no-local, 6=iso-graph. [oppoCameraTail] uses 0..9, or 255 for auto.
  static ConversionResult convert(
    String inputPath,
    String outputPath, {
    int oppoCompat = 0,
    int oppoCameraTail = 255,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool gainMap444 = false,
    bool applePortrait = false,
  }) {
    final input = inputPath.toNativeUtf8();
    final output = outputPath.toNativeUtf8();
    final cfg = calloc<ConvertConfig>();
    cfg.ref.oppoCompat = oppoCompat.clamp(0, 6);
    cfg.ref.oppoCameraTail = oppoCameraTail.clamp(0, 255);
    cfg.ref.strictTmap = gainMap444 ? 0x80 : 0;
    cfg.ref.applePhotographicStyles = applePhotographicStyles3
        ? 2
        : (applePhotographicStyles ? 1 : 0);
    cfg.ref.applePortrait = applePortrait ? 1 : 0;
    try {
      return _convert(input, output, cfg);
    } finally {
      calloc.free(input);
      calloc.free(output);
      calloc.free(cfg);
    }
  }

  /// Convert like [convert], but report tile progress into the given
  /// [progressHandle] (from [progressBegin]) so the caller can poll this
  /// conversion's real progress via [readProgressFor] while sibling
  /// conversions run concurrently.
  static ConversionResult convertWithProgress(
    String inputPath,
    String outputPath, {
    required int progressHandle,
    int oppoCompat = 0,
    int oppoCameraTail = 255,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool gainMap444 = false,
    bool applePortrait = false,
  }) {
    final input = inputPath.toNativeUtf8();
    final output = outputPath.toNativeUtf8();
    final cfg = calloc<ConvertConfig>();
    cfg.ref.oppoCompat = oppoCompat.clamp(0, 6);
    cfg.ref.oppoCameraTail = oppoCameraTail.clamp(0, 255);
    cfg.ref.strictTmap = gainMap444 ? 0x80 : 0;
    cfg.ref.applePhotographicStyles = applePhotographicStyles3
        ? 2
        : (applePhotographicStyles ? 1 : 0);
    cfg.ref.applePortrait = applePortrait ? 1 : 0;
    try {
      return _convertWithProgress(input, output, cfg, progressHandle);
    } finally {
      calloc.free(input);
      calloc.free(output);
      calloc.free(cfg);
    }
  }

  /// Allocate a Rust progress handle on the calling thread. Poll it with
  /// [readProgressFor] while the conversion runs on a worker isolate, then
  /// release it with [progressEnd].
  static int progressBegin() => _progressBegin();

  /// Release a progress handle allocated by [progressBegin].
  static void progressEnd(int handle) => _progressEnd(handle);

  /// Signal cancellation to an in-flight conversion bound to [handle].
  static void progressCancel(int handle) {
    if (handle != 0) _progressCancel(handle);
  }

  static bool verifyOutput(String path) {
    final ptr = path.toNativeUtf8();
    try {
      return _verifyOutput(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  static bool verifyStylesOutput(String path) {
    final ptr = path.toNativeUtf8();
    try {
      return _verifyStylesOutput(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  /// `xdremux_verify_styles3_output`: Styles 2, the `texture_styles` item and
  /// the semantic mattes are all in the file.
  ///
  /// An engine that predates the verifier has no such symbol. There the
  /// Styles 2 check stands in for it, as it did before.
  static bool verifyStyles3Output(String path) {
    try {
      final ptr = path.toNativeUtf8();
      try {
        return _verifyStyles3Output(ptr);
      } finally {
        calloc.free(ptr);
      }
    } catch (_) {
      return verifyStylesOutput(path);
    }
  }

  /// Whether the file at [path] already is the result of a request for
  /// [applePhotographicStyles], [applePhotographicStyles3] and
  /// [applePortrait].
  ///
  /// Being a complete ISO gain-map file is not enough: an iPhone original is
  /// one too. The file is the requested result when every layer the request
  /// asks for is already in it.
  static bool carriesRequestedOutput(
    String path, {
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool applePortrait = false,
  }) {
    if (!verifyOutput(path)) return false;
    if (applePhotographicStyles && !verifyStylesOutput(path)) return false;
    if (applePhotographicStyles3 && !verifyStyles3Output(path)) return false;
    if (applePortrait && !verifyPortraitOutput(path)) return false;
    return true;
  }

  static bool verifyHuaweiPortraitOutput(String path) {
    final ptr = path.toNativeUtf8();
    try {
      return _verifyHuaweiPortraitOutput(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  static bool verifyPortraitOutput(String path) {
    try {
      final ptr = path.toNativeUtf8();
      try {
        return _verifyPortraitOutput(ptr);
      } finally {
        calloc.free(ptr);
      }
    } catch (_) {
      // Older platform bundles may not have the new structural verifier yet.
      return verifyOutput(path);
    }
  }

  /// Inspect a photo for Motion Photo structure (Android V1 / legacy
  /// MicroVideo / HEIF mpvd / OPPO LPEX). Returns a JSON-decoded report with
  /// `isMotionPhoto` and, when present, still/video byte ranges.
  static Map<String, dynamic> motionPhotoInspect(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      final report = _motionPhotoInspect(pathPtr);
      if (report == ffi.nullptr) {
        return <String, dynamic>{'isMotionPhoto': false};
      }
      final decoded = jsonDecode(report.toDartString());
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : {'isMotionPhoto': false};
    } finally {
      calloc.free(pathPtr);
    }
  }

  /// Inspect a Huawei HEIC without decoding or rewriting it.
  static Map<String, dynamic> inspectHuawei(String inputPath) {
    final input = inputPath.toNativeUtf8();
    try {
      final report = _huaweiInspect(input);
      try {
        if (report == ffi.nullptr) {
          return <String, dynamic>{
            'schema': 'xdremux-huawei-heic-v1',
            'status': 'null-report',
            'isHuaweiHdr': false,
          };
        }
        final decoded = jsonDecode(report.toDartString());
        if (decoded is Map) {
          return decoded.map((key, value) => MapEntry(key.toString(), value));
        }
      } finally {
        if (report != ffi.nullptr) _freeString(report);
      }
    } finally {
      calloc.free(input);
    }
    return <String, dynamic>{
      'schema': 'xdremux-huawei-heic-v1',
      'status': 'invalid-report',
      'isHuaweiHdr': false,
    };
  }

  /// Remux a native Huawei Portrait HEIC into an Apple-compatible Portrait HEIC.
  static Map<String, dynamic> remuxHuaweiPortrait(String inputPath, String outputPath) {
    final inPtr = inputPath.toNativeUtf8();
    final outPtr = outputPath.toNativeUtf8();
    try {
      final res = _remuxHuaweiPortrait(inPtr, outPtr);
      if (res == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'error': 'Rust remux Huawei portrait returned null',
        };
      }
      try {
        final decoded = jsonDecode(res.toDartString());
        if (decoded is Map) {
          return Map<String, dynamic>.from(decoded);
        }
        return <String, dynamic>{
          'success': false,
          'error': 'Malformed response from remux Huawei portrait',
        };
      } finally {
        _freeString(res);
      }
    } finally {
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }

  /// Split a Motion Photo into still image + video files under [outDir].
  /// OPPO dual-stream files also yield a `primaryVideoPath` (high quality).
  static Map<String, dynamic> motionPhotoSplit(String path, String outDir) {
    final pathPtr = path.toNativeUtf8();
    final outPtr = outDir.toNativeUtf8();
    try {
      final report = _motionPhotoSplit(pathPtr, outPtr);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust motion photo split returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Rust motion photo split returned an invalid report',
      };
    } finally {
      calloc.free(pathPtr);
      calloc.free(outPtr);
    }
  }

  /// Compose an Apple Live Photo pair (HEIC still + MOV video) from the
  /// original Motion Photo [sourcePath] and the converted still [stillPath].
  /// Writes `<stem>.heic` / `<stem>.mov` into [outDir].
  static Map<String, dynamic> makeLivePhoto(
    String sourcePath,
    String stillPath,
    String outDir,
  ) {
    final sourcePtr = sourcePath.toNativeUtf8();
    final stillPtr = stillPath.toNativeUtf8();
    final outPtr = outDir.toNativeUtf8();
    try {
      final report = _makeLivePhoto(sourcePtr, stillPtr, outPtr);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust live photo composer returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Rust live photo composer returned an invalid report',
      };
    } finally {
      calloc.free(sourcePtr);
      calloc.free(stillPtr);
      calloc.free(outPtr);
    }
  }

  /// Package a composed still + MOV pair into an Apple Live Photo `.pvt`
  /// bundle directory at [bundlePath]. The pair is verified and copied
  /// unchanged; an existing bundle of the same name is replaced.
  static Map<String, dynamic> makeLivePhotoBundle(
    String stillPath,
    String movPath,
    String bundlePath,
  ) {
    final stillPtr = stillPath.toNativeUtf8();
    final movPtr = movPath.toNativeUtf8();
    final bundlePtr = bundlePath.toNativeUtf8();
    try {
      final report = _makeLivePhotoBundle(stillPtr, movPtr, bundlePtr);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust live photo bundler returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Rust live photo bundler returned an invalid report',
      };
    } finally {
      calloc.free(stillPtr);
      calloc.free(movPtr);
      calloc.free(bundlePtr);
    }
  }

  /// Copy a composed still + MOV pair to its final paths [outStillPath] and
  /// [outMovPath]. With [replace] files already there are replaced; without
  /// it an existing file fails the call with `targetExists: true` and nothing
  /// is touched. Rust checks the pair, writes it, and reads both outputs back
  /// before reporting success; on failure it removes what it wrote, restores
  /// what it replaced, and says so in `errorMessage`.
  static Map<String, dynamic> publishLivePhotoPair(
    String stillPath,
    String movPath,
    String outStillPath,
    String outMovPath, {
    required bool replace,
  }) {
    final stillPtr = stillPath.toNativeUtf8();
    final movPtr = movPath.toNativeUtf8();
    final outStillPtr = outStillPath.toNativeUtf8();
    final outMovPtr = outMovPath.toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _publishLivePhotoPair(
        stillPtr,
        movPtr,
        outStillPtr,
        outMovPtr,
        replace ? 1 : 0,
      );
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust live photo publisher returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Rust live photo publisher returned an invalid report',
      };
    } finally {
      if (report != ffi.nullptr) _freeString(report);
      calloc.free(stillPtr);
      calloc.free(movPtr);
      calloc.free(outStillPtr);
      calloc.free(outMovPtr);
    }
  }

  /// Validate a `.pvt` bundle: metadata.plist, one still + one MOV with the
  /// same stem, and matching content identifiers.
  static bool livePhotoBundleValid(String bundlePath) {
    final p = bundlePath.toNativeUtf8();
    try {
      return _livePhotoBundleValid(p) != 0;
    } finally {
      calloc.free(p);
    }
  }

  /// Inspect detailed EXIF and HDR GainMap properties of a photo.
  static Map<String, dynamic> inspectPhotoDetails(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      final report = _inspectPhotoDetails(pathPtr);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust inspect photo details returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Malformed report from Rust inspect photo details',
      };
    } finally {
      calloc.free(pathPtr);
    }
  }

  /// Validate that a still HEIC + MOV form a consistent Apple Live Photo
  /// pair (content identifiers match on both sides).
  static bool livePhotoPairValid(String stillPath, String movPath) {
    final a = stillPath.toNativeUtf8();
    final b = movPath.toNativeUtf8();
    try {
      return _livePhotoPairValid(a, b) != 0;
    } catch (_) {
      return false;
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Verify local contracts and exercise all model adapters on a worker isolate.
  static Map<String, dynamic> verifyStyles3Models(Styles3Options options) {
    final dir = options.modelsDir.toNativeUtf8();
    final profile = options.modelProfile.toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _modelsReport(dir, profile, false);
      if (report == ffi.nullptr) throw StateError('Empty model report');
      return jsonDecode(report.toDartString()) as Map<String, dynamic>;
    } finally {
      calloc.free(dir);
      calloc.free(profile);
      if (report != ffi.nullptr) _freeString(report);
    }
  }

  /// Run the unified Rust pipeline (`xdremux_convert_pipeline`): conversion /
  /// Styles 2 upgrade, Styles 3 inference + assembly + NeutrinoCore readback
  /// (native on macOS 27+ Apple Silicon, Standard elsewhere), verification, and
  /// transactional output publication.
  static Map<String, dynamic> convertPipeline(
    String inputPath,
    String outputPath, {
    AndroidMotionOptions? androidMotion,
    bool allowLossy = false,
    bool allowMotionFallback = false,
    String heifDecoder = 'libheif',
    required String outputMode,
    String outputContainer = 'heic',
    int jpegQuality = 95,
    required String oppoCompatibility,
    required String oppoCameraTail,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    Styles3Options styles3Options = const Styles3Options(),
    bool applePortrait = false,
    String? hevcEncoder,
    bool gainMap444 = false,
    int progressHandle = 0,
  }) {
    final inPtr = inputPath.toNativeUtf8();
    final outPtr = outputPath.toNativeUtf8();
    final cfgJson = jsonEncode(<String, dynamic>{
      'heifDecoder': hasLibheif ? heifDecoder : 'rust',
      'outputMode': outputMode,
      'outputContainer': outputContainer,
      'jpegQuality': jpegQuality.clamp(1, 100),
      'oppoCompatibility': oppoCompatibility,
      'oppoCameraTail': oppoCameraTail,
      'applePhotographicStyles': applePhotographicStyles,
      'applePhotographicStyles3': applePhotographicStyles3,
      if (androidMotion != null) ...{
        ...androidMotion.toJson(),
        'allowLossy': allowLossy,
        'allowMotionFallback': allowMotionFallback,
      },
      if (applePhotographicStyles3) ...styles3Options.request,
      'applePortrait': applePortrait,
      if (hevcEncoder != null) 'hevcEncoder': hevcEncoder,
      'gainMap444': gainMap444,
    }).toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _convertPipeline(inPtr, outPtr, cfgJson, progressHandle);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'stage': 'convert',
          'errorMessage': 'Rust pipeline returned null report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      return <String, dynamic>{
        'success': false,
        'stage': 'convert',
        'errorMessage': 'Rust pipeline returned malformed JSON report',
      };
    } catch (e) {
      return <String, dynamic>{
        'success': false,
        'stage': 'convert',
        'errorMessage': '$e',
      };
    } finally {
      if (report != ffi.nullptr) _freeString(report);
      calloc.free(inPtr);
      calloc.free(outPtr);
      calloc.free(cfgJson);
    }
  }

  /// Read-only plan of the unified Rust pipeline (`xdremux_plan_output`) for
  /// one input under the given settings: whether a run would convert it and,
  /// if not, why. Never writes anything.
  static Map<String, dynamic> planOutput(
    String inputPath, {
    AndroidMotionOptions? androidMotion,
    bool allowLossy = false,
    bool allowMotionFallback = false,
    String heifDecoder = 'libheif',
    required String outputMode,
    String outputContainer = 'heic',
    required String oppoCompatibility,
    required String oppoCameraTail,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    Styles3Options styles3Options = const Styles3Options(),
    bool applePortrait = false,
  }) {
    final inPtr = inputPath.toNativeUtf8();
    final cfgJson = jsonEncode(<String, dynamic>{
      'heifDecoder': hasLibheif ? heifDecoder : 'rust',
      'outputMode': outputMode,
      'outputContainer': outputContainer,
      'oppoCompatibility': oppoCompatibility,
      'oppoCameraTail': oppoCameraTail,
      'applePhotographicStyles': applePhotographicStyles,
      'applePhotographicStyles3': applePhotographicStyles3,
      if (androidMotion != null) ...{
        ...androidMotion.toJson(),
        'allowLossy': allowLossy,
        'allowMotionFallback': allowMotionFallback,
      },
      if (applePhotographicStyles3) ...styles3Options.request,
      'applePortrait': applePortrait,
    }).toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _planOutput(inPtr, cfgJson);
      if (report == ffi.nullptr) {
        return <String, dynamic>{'success': false, 'errorMessage': 'Rust plan returned null report'};
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      return <String, dynamic>{'success': false, 'errorMessage': 'Rust plan returned malformed JSON report'};
    } catch (e) {
      return <String, dynamic>{'success': false, 'errorMessage': '$e'};
    } finally {
      if (report != ffi.nullptr) _freeString(report);
      calloc.free(inPtr);
      calloc.free(cfgJson);
    }
  }

  /// Verify a dual-layer ISO 21496-1 HDR JPEG output.
  static bool verifyHdrJpegOutput(String path) {
    final p = path.toNativeUtf8();
    try {
      return _verifyHdrJpegOutput(p);
    } catch (_) {
      return false;
    } finally {
      calloc.free(p);
    }
  }

  /// Discover a verified same-stem Apple Live Photo companion video next to
  /// [stillPath].
  static Map<String, dynamic> discoverAppleLiveMovie(String stillPath) {
    final p = stillPath.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _discoverAppleLiveMovie(p);
      if (ptr == ffi.nullptr) return <String, dynamic>{'found': false};
      final decoded = jsonDecode(ptr.toDartString());
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{'found': false};
    } catch (_) {
      return <String, dynamic>{'found': false};
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(p);
    }
  }

  /// Verify an explicit Apple Live Photo `(stillPath, moviePath)` pair.
  static Map<String, dynamic> verifyAppleLivePair(
    String stillPath,
    String moviePath,
  ) {
    final s = stillPath.toNativeUtf8();
    final m = moviePath.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _verifyAppleLivePair(s, m);
      if (ptr == ffi.nullptr) {
        return <String, dynamic>{
          'paired': false,
          'errorMessage': 'Rust verify_apple_live_pair returned null',
        };
      }
      final decoded = jsonDecode(ptr.toDartString());
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{
        'paired': false,
        'errorMessage': 'Malformed JSON from verify_apple_live_pair',
      };
    } catch (e) {
      return <String, dynamic>{'paired': false, 'errorMessage': '$e'};
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(s);
      calloc.free(m);
    }
  }

  /// Export a verified Apple Live Photo pair as a single Google Motion Photo
  /// ([target]: `'google-heic'` or `'google-jpeg'`).
  static Map<String, dynamic> exportGoogleMotionPhoto(
    String stillPath,
    String moviePath,
    String outputPath,
    String target, {
    int jpegQuality = 95,
  }) {
    final s = stillPath.toNativeUtf8();
    final m = moviePath.toNativeUtf8();
    final o = outputPath.toNativeUtf8();
    final t = target.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _exportGoogleMotionPhotoWithQuality(
        s,
        m,
        o,
        t,
        jpegQuality.clamp(1, 100),
      );
      if (ptr == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust export_google_motion_photo returned null',
        };
      }
      final decoded = jsonDecode(ptr.toDartString());
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Malformed JSON from export_google_motion_photo',
      };
    } catch (e) {
      return <String, dynamic>{'success': false, 'errorMessage': '$e'};
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(s);
      calloc.free(m);
      calloc.free(o);
      calloc.free(t);
    }
  }

  /// Verify a Google Motion Photo output for [target] (`'google-heic'` or
  /// `'google-jpeg'`).
  static bool verifyGoogleMotionPhotoOutput(String path, String target) {
    final p = path.toNativeUtf8();
    final t = target.toNativeUtf8();
    try {
      return _verifyGoogleMotionPhotoOutput(p, t);
    } catch (_) {
      return false;
    } finally {
      calloc.free(p);
      calloc.free(t);
    }
  }

  /// Pair an already-converted Apple Live Photo still with its source MOV,
  /// adding Photographic Styles companion movie tracks when needed, and
  /// publish as a `.pvt` bundle ([bundle] == true) or sibling `.heic` + `.mov`.
  static Map<String, dynamic> pairAppleLiveMovie(
    String stillPath,
    String sourceMoviePath, {
    bool bundle = false,
  }) {
    final s = stillPath.toNativeUtf8();
    final m = sourceMoviePath.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _pairAppleLiveMovie(s, m, bundle ? 1 : 0);
      if (ptr == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'errorMessage': 'Rust pair_apple_live_movie returned null',
        };
      }
      final decoded = jsonDecode(ptr.toDartString());
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      return <String, dynamic>{
        'success': false,
        'errorMessage': 'Malformed JSON from pair_apple_live_movie',
      };
    } catch (e) {
      return <String, dynamic>{'success': false, 'errorMessage': '$e'};
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(s);
      calloc.free(m);
    }
  }

  /// Unified Photographic Styles 3 upgrade/application entry point
  /// (`xdremux_apply_styles3`). Fails atomically without overwriting output.
  static Map<String, dynamic> applyStyles3(
    String inputPath,
    String outputPath, {
    int grainSeed = 0,
  }) {
    final a = inputPath.toNativeUtf8();
    final b = outputPath.toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _applyStyles3(a, b, grainSeed);
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'stage': 'styles3',
          'errorMessage': 'Rust apply_styles3 returned null report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      return <String, dynamic>{
        'success': false,
        'stage': 'styles3',
        'errorMessage': 'Rust apply_styles3 returned malformed JSON report',
      };
    } catch (e) {
      return <String, dynamic>{
        'success': false,
        'stage': 'styles3',
        'errorMessage': '$e',
      };
    } finally {
      if (report != ffi.nullptr) _freeString(report);
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Post-process a converted HEIC to carry a Standard Photographic Styles 3
  /// `texture_styles` item. Returns true on success.
  static bool injectTextureStyles(String inputPath, String outputPath, int grainSeed) {
    final a = inputPath.toNativeUtf8();
    final b = outputPath.toNativeUtf8();
    try {
      return _injectTextureStyles(a, b, grainSeed) != 0;
    } catch (_) {
      return false;
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Inject the 12 zero-content 2026 semantic part-matte items. Returns true
  /// on success.
  static bool injectSemanticMattes(String inputPath, String outputPath) {
    final a = inputPath.toNativeUtf8();
    final b = outputPath.toNativeUtf8();
    try {
      return _injectSemanticMattes(a, b) != 0;
    } catch (_) {
      return false;
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// 2023 styles item. Photographic Styles 3 adds the other two bits.
  static const int styleLayerStyles = 1;
  static const int styleLayerTexture = 2;
  static const int styleLayerMattes = 4;

  /// Attach selected Photographic Styles layers onto an existing HEIC.
  ///
  /// Used after the Huawei portrait remux so portrait and styles share one
  /// output. Returns {status, added, message?}.
  static Map<String, dynamic> attachStyleLayers(
    String inputPath,
    String outputPath,
    int grainSeed,
    int flags,
  ) {
    final a = inputPath.toNativeUtf8();
    final b = outputPath.toNativeUtf8();
    ffi.Pointer<Utf8> ptr = ffi.nullptr;
    try {
      ptr = _attachStyleLayers(a, b, grainSeed, flags);
      if (ptr == ffi.nullptr) {
        return {'status': 'error', 'message': 'attach style layers returned null'};
      }
      final json = ptr.toDartString();
      final decoded = jsonDecode(json);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return {'status': 'error', 'message': 'attach style layers returned malformed JSON'};
    } catch (e) {
      return {'status': 'error', 'message': '$e'};
    } finally {
      if (ptr != ffi.nullptr) _freeString(ptr);
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Styles attach for non-OPPO HEIC inputs. Returns
  /// {status: attached|already-complete|error, added: [...], message?}.
  static Map<String, dynamic> attachStyles(
    String inputPath,
    String outputPath, {
    int grainSeed = 104,
  }) {
    final a = inputPath.toNativeUtf8();
    final b = outputPath.toNativeUtf8();
    try {
      final ptr = _attachStyles(a, b, grainSeed);
      final json = ptr.toDartString();
      return jsonDecode(json) as Map<String, dynamic>;
    } catch (_) {
      return {'status': 'error', 'message': 'attach styles FFI failed'};
    } finally {
      calloc.free(a);
      calloc.free(b);
    }
  }

  /// Run the portable Rust returned-photo writeback path.
  static Map<String, dynamic> writebackReturnedPhoto({
    String? originalPath,
    required String returnedPath,
    required String outputPath,
    required String outputMode,
    required bool restoreWatermark,
  }) {
    final original = originalPath?.toNativeUtf8() ?? ffi.nullptr;
    final returned = returnedPath.toNativeUtf8();
    final output = outputPath.toNativeUtf8();
    ffi.Pointer<Utf8> report = ffi.nullptr;
    try {
      report = _writebackReturnedPhoto(
        original,
        returned,
        output,
        outputMode == 'oppo' ? 1 : 0,
        restoreWatermark ? 1 : 0,
      );
      if (report == ffi.nullptr) {
        return <String, dynamic>{
          'success': false,
          'outputValid': false,
          'errorMessage': 'Rust writeback returned an empty report',
        };
      }
      final decoded = jsonDecode(report.toDartString());
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      return <String, dynamic>{
        'success': false,
        'outputValid': false,
        'errorMessage': 'Rust writeback returned an invalid report',
      };
    } finally {
      if (report != ffi.nullptr) _freeString(report);
      if (original != ffi.nullptr) calloc.free(original);
      calloc.free(returned);
      calloc.free(output);
    }
  }

  static void freeResult(ConversionResult result) {
    _freeResult(result);
  }

  static void freeClassificationResult(ClassificationResult result) {
    _freeClassificationResult(result);
  }

  /// Read the current conversion progress.
  ///
  /// Returns `(stage, current, total)`.
  /// Stage: 0=idle, 1=extract, 2=decode, 3=encode tiles, 4=assemble.
  static (int, int, int) readProgress() {
    final buf = calloc<ffi.Uint32>(3);
    try {
      _readProgress(buf);
      return (buf[0], buf[1], buf[2]);
    } finally {
      calloc.free(buf);
    }
  }

  /// Read progress for the conversion bound to [handle] (from
  /// [progressBegin]). Returns (0, 0, 0) once the handle is released.
  static (int, int, int) readProgressFor(int handle) {
    final buf = calloc<ffi.Uint32>(3);
    try {
      _readProgressFor(handle, buf);
      return (buf[0], buf[1], buf[2]);
    } finally {
      calloc.free(buf);
    }
  }

  /// Extract an embedded JPEG thumbnail from a HEIC file.
  ///
  /// Returns JPEG bytes or null if no thumbnail is found.
  static Uint8List? extractThumbnail(String inputPath) {
    final path = inputPath.toNativeUtf8();
    try {
      final result = _extractThumbnail(path);
      if (!result.success || result.data == ffi.nullptr || result.len == 0) {
        _freeThumbnail(result);
        return null;
      }
      final bytes = result.data.asTypedList(result.len);
      final copy = Uint8List.fromList(bytes);
      _freeThumbnail(result);
      return copy;
    } finally {
      calloc.free(path);
    }
  }

  /// For Android's Gainmap. The base is already decoded and oriented by
  /// ImageDecoder. Read the smaller companion off the UI isolate.
  static Map<String, Object>? previewGainMap(String path, int width, int height) {
    Float32List rgb(ffi.Array<ffi.Float> v) =>
        Float32List.fromList([v[0], v[1], v[2]]);
    final input = path.toNativeUtf8();
    try {
      final gain = _previewGainMap(input, width, height);
      final pixels = gain.rgba;
      try {
        if (!pixels.success) return null;
        return {
          'width': gain.width,
          'height': gain.height,
          'rgba': Uint8List.fromList(pixels.data.asTypedList(pixels.len)),
          'ratioMin': rgb(gain.ratioMin),
          'ratioMax': rgb(gain.ratioMax),
          'gamma': rgb(gain.gamma),
          'epsilonSdr': rgb(gain.epsilonSdr),
          'epsilonHdr': rgb(gain.epsilonHdr),
          'displaySdr': gain.displaySdr,
          'displayHdr': gain.displayHdr,
          'alternatePrimaries': gain.alternatePrimaries,
        };
      } finally {
        _freeThumbnail(pixels);
      }
    } finally {
      calloc.free(input);
    }
  }

  /// Primary SDR preview; missing additive API is handled by the service.
  static Uint8List? renderThumbnail(String inputPath, {int maxPixelSize = 320}) {
    final render = _lib.lookupFunction<
        ThumbnailResult Function(ffi.Pointer<Utf8>, ffi.Uint32),
        ThumbnailResult Function(ffi.Pointer<Utf8>, int)>('xdremux_render_thumbnail');
    final path = inputPath.toNativeUtf8();
    try {
      final result = render(path, maxPixelSize.clamp(1, 2048));
      try {
        if (!result.success || result.data == ffi.nullptr || result.len == 0) return null;
        return Uint8List.fromList(result.data.asTypedList(result.len));
      } finally {
        _freeThumbnail(result);
      }
    } finally {
      calloc.free(path);
    }
  }

  /// Parse a HEIC, reconstruct the gain map, and pack each 512×512 tile as
  /// YUV420 (I420) into one contiguous buffer (Y,U,V per tile). Returns the
  /// owned [PreparedTilesResult]; caller must [freePrepared] it when done.
  static PreparedTilesResult prepareTiles(
    String inputPath, {
    int oppoCompat = 0,
    int oppoCameraTail = 255,
    int progressHandle = 0,
  }) {
    final path = inputPath.toNativeUtf8();
    final cfg = calloc<ConvertConfig>();
    cfg.ref.oppoCompat = oppoCompat.clamp(0, 6);
    cfg.ref.oppoCameraTail = oppoCameraTail.clamp(0, 255);
    cfg.ref.strictTmap = 0;
    try {
      return _prepareTiles(path, cfg, progressHandle);
    } finally {
      calloc.free(path);
      calloc.free(cfg);
    }
  }

  /// Free a [PreparedTilesResult] from [prepareTiles].
  static void freePrepared(PreparedTilesResult result) => _freePrepared(result);

  /// Report per-tile encode progress into a Rust progress handle (from
  /// [progressBegin]) so the UI can show real tile progress during the
  /// Dart-side MediaCodec loop.
  static void progressReport(int handle, int current, int total) {
    _progressReport(handle, current, total);
  }

  /// Assemble the final HEIC from externally-encoded per-tile HEVC byte
  /// streams. [opaque] comes from a [PreparedTilesResult]. Returns a
  /// [ConversionResult] that the caller must free.
  static ConversionResult assembleTiles(
    ffi.Pointer<ffi.Void> opaque,
    List<Uint8List> tileStreams,
    String outputPath, {
    int progressHandle = 0,
  }) {
    // Copy each stream into a native buffer; Rust copies it out synchronously.
    final ptrs = calloc<ffi.Pointer<ffi.Uint8>>(tileStreams.length);
    final lengths = calloc<ffi.IntPtr>(tileStreams.length);
    final natives = <ffi.Pointer<ffi.Uint8>>[];
    try {
      for (var i = 0; i < tileStreams.length; i++) {
        final stream = tileStreams[i];
        final native = calloc<ffi.Uint8>(stream.length);
        native.asTypedList(stream.length).setAll(0, stream);
        natives.add(native);
        ptrs[i] = native;
        lengths[i] = stream.length;
      }
      final out = outputPath.toNativeUtf8();
      try {
        return _assembleTiles(
          opaque,
          ptrs,
          lengths,
          tileStreams.length,
          out,
          progressHandle,
        );
      } finally {
        calloc.free(out);
      }
    } finally {
      for (final n in natives) {
        calloc.free(n);
      }
      calloc.free(ptrs);
      calloc.free(lengths);
    }
  }
}
