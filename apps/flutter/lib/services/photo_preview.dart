import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import 'conversion_backend.dart';
import 'output_export_service.dart';
import 'xdremux_service.dart';

enum PreviewRole { source, hdrPreview, output, previous }

/// A planned path can point at an unrelated file. Match the result actions,
/// including the last published still during a redo.
String? previewOutputPath(QueueItem item) {
  if ((!item.isSuccessful && !item.hasRedoResult) ||
      resultUsesInputFor(item) ||
      !canUseOutputResult(item)) {
    return null;
  }
  return resultOutputPathFor(item);
}

typedef PreviewRequest = ({
  String id,
  String input,
  String? output,
  String? hdrKind,
  DateTime? finishedAt,
  bool previous,
  bool running,
});

PreviewRequest previewRequestFor(QueueItem item, {String? inspectedKind}) => (
  id: item.id,
  input: item.inputPath,
  output: previewOutputPath(item),
  hdrKind: item.hdrKind ?? inspectedKind,
  finishedAt: item.finishedAt,
  previous: item.hasRedoResult,
  running: item.status == QueueItemStatus.running,
);

const photoPreviewViewType = 'xdremux/photo-preview';
const _channel = MethodChannel(photoPreviewViewType);

/// One display-sized photo. Native views share the same decoded image on the
/// detail card and in the viewer. Other backends keep a single SDR frame.
class PreviewFrame {
  PreviewFrame({
    required this.width,
    required this.height,
    this.nativeId,
    this.image,
    this.displayHdr = false,
    this.hasGainMap = false,
  });

  final int width;
  final int height;
  final int? nativeId;
  final ui.Image? image;
  final bool displayHdr;
  final bool hasGainMap;

  bool get isHdr => displayHdr && hasGainMap;
  double get aspect => width / height;

  void compare(bool sdr) {
    if (isHdr && nativeId != null) {
      unawaited(
        _channel.invokeMethod<void>('compare', {'id': nativeId, 'sdr': sdr}),
      );
    }
  }

  void dispose() {
    image?.dispose();
    if (nativeId != null) {
      unawaited(_channel.invokeMethod<void>('release', nativeId));
    }
  }
}

/// Decode without going through the photo-wall cache. Re-conversion may
/// replace the bytes at the same path, even while the detail page is open.
Future<PreviewFrame?> decodePreview(String path) async {
  if (!await File(path).exists()) return null;
  bool? androidDisplayHdr;
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('prepare', {
        'path': path,
        'maxPixelSize': 3072,
      });
      if (info != null && info['id'] != null) {
        return PreviewFrame(
          nativeId: info['id'] as int,
          width: info['width'] as int,
          height: info['height'] as int,
          displayHdr: info['displayHdr'] == true,
          hasGainMap: info['hasGainMap'] == true,
        );
      }
      androidDisplayHdr = info?['displayHdr'] as bool?;
    } on MissingPluginException {
      // The Dart test runner has no native view registry.
    } on PlatformException catch (error) {
      debugPrint('Native photo preview: ${error.message}');
    }
  }
  // ImageDecoder has already rejected this file. Decode just the primary
  // with the core, without retrying the same HEVC decoder on the UI path.
  final data = androidDisplayHdr != null
      ? await Isolate.run(
          () => XdRemuxFFI.renderThumbnail(path, maxPixelSize: 2048),
        )
      : await XdRemuxService.generateThumbnail(path, maxPixelSize: 2048);
  if (data == null || data.isEmpty) return null;
  final codec = await ui.instantiateImageCodec(data);
  try {
    final image = (await codec.getNextFrame()).image;
    return PreviewFrame(
      width: image.width,
      height: image.height,
      image: image,
      displayHdr: androidDisplayHdr ?? false,
    );
  } finally {
    codec.dispose();
  }
}

/// A viewer session owns one high-resolution decode. Only the most recently
/// settled page can start a render. Paging, closing or publishing a result
/// cancels the preview work without touching the queue's conversion handle.
class PhotoPreviewController extends ChangeNotifier {
  PhotoPreviewController({
    Future<PreviewFrame?> Function(String) decode = decodePreview,
    this.render,
  }) : _decode = decode;

  final Future<PreviewFrame?> Function(String) _decode;
  final Future<bool> Function(String input, String output)? render;
  PreviewRequest? _request;
  int _revision = 0;
  int _handle = 0;
  bool _busy = false;
  bool _disposed = false;
  bool _pending = false;

  PreviewFrame? _frame;
  PreviewFrame? get frame => _frame;
  String? get itemId => _request?.id;
  PreviewRole role = PreviewRole.source;
  bool loading = false;
  bool rendering = false;
  bool outputUnavailable = false;

  bool get showingSdr {
    final frame = _frame;
    if (frame == null || frame.isHdr || outputUnavailable) return false;
    final hdrSource = switch (_request?.hdrKind) {
      'iso' || 'apple' || 'uhdr' || 'lhdr' || 'uhdr-jpeg' => true,
      _ => false,
    };
    return frame.hasGainMap || hdrSource;
  }

  void select(PreviewRequest request) {
    if (_request == request) return;
    _cancel();
    if (request.id != itemId || request.input != _request?.input) {
      _replace(null, PreviewRole.source);
    }
    _request = request;
    loading = true;
    outputUnavailable = false;
    _revision++;
    _pending = true;
    unawaited(_pump());
    notifyListeners();
  }

  void _cancel() {
    _pending = false;
    rendering = false;
    if (_handle != 0) XdRemuxFFI.progressCancel(_handle);
  }

  void _replace(PreviewFrame? next, PreviewRole nextRole) {
    _frame?.dispose();
    _frame = next;
    role = nextRole;
  }

  bool _current(int revision) => !_disposed && _revision == revision;

  Future<PreviewFrame?> _read(String path) async {
    try {
      return await _decode(path);
    } catch (error) {
      debugPrint('Photo preview: $error');
      return null;
    }
  }

  Future<void> _pump() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_pending && !_disposed) {
        _pending = false;
        final revision = _revision;
        await _load(_request!, revision);
        if (_current(revision)) {
          loading = rendering = false;
          notifyListeners();
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _load(PreviewRequest request, int revision) async {
    var path = request.output ?? request.input;
    var next = await _read(path);
    if (!_current(revision)) {
      next?.dispose();
      return;
    }
    if (next == null && request.output != null) {
      outputUnavailable = true;
      path = request.input;
      next = await _read(path);
      if (!_current(revision)) {
        next?.dispose();
        return;
      }
    }
    final source = path == request.input;
    final targetRole = source
        ? PreviewRole.source
        : request.previous
        ? PreviewRole.previous
        : PreviewRole.output;
    _replace(next, targetRole);
    if (next == null || !next.displayHdr || next.isHdr || request.running) {
      return;
    }

    // ColorOS can decode some OPPO HEICs directly. For standard HEICs with
    // an unrecognized gain map use ISO dual-layer JPEG on Android. Apple's
    // decoder needs the core's HEIC for a private ProXDR source.
    final proXdr = request.hdrKind == 'uhdr' || request.hdrKind == 'lhdr';
    final androidHeic =
        Platform.isAndroid &&
        RegExp(r'\.hei[cf]$', caseSensitive: false).hasMatch(path) &&
        (!source || request.hdrKind == 'iso' || request.hdrKind == 'apple');
    if (!(source && proXdr) && !androidHeic) return;
    loading = false;
    rendering = true;
    notifyListeners();

    Directory? directory;
    try {
      directory = await Directory.systemTemp.createTemp('xdremux-preview-');
      if (!_current(revision)) return;
      final output =
          '${directory.path}/photo.${Platform.isAndroid ? "jpg" : "heic"}';
      if (!await (render ?? _render)(path, output) || !_current(revision)) {
        return;
      }
      final hdr = await _read(output);
      if (!_current(revision) || hdr == null || !hdr.isHdr) {
        hdr?.dispose();
        return;
      }
      _replace(hdr, source ? PreviewRole.hdrPreview : targetRole);
    } catch (error) {
      debugPrint('HDR preview: $error');
    } finally {
      // Native frames own their pixels. The temporary file is neither an
      // output nor a checkpoint and never has to survive this decode.
      try {
        await directory?.delete(recursive: true);
      } on FileSystemException catch (error) {
        debugPrint('Remove photo preview: $error');
      }
    }
  }

  Future<bool> _render(String input, String output) async {
    _handle = XdRemuxFFI.progressBegin();
    try {
      final report = await RustConversionBackend().convert(
        ConversionRequest(
          id: 'preview',
          backend: ConversionBackend.rust,
          inputPath: input,
          outputPath: output,
          outputMode: OutputMode.apple,
          outputContainer: Platform.isAndroid
              ? OutputContainer.jpeg
              : OutputContainer.heic,
          oppoCompat: 0,
          oppoCameraTail: 0,
          progressHandle: _handle,
        ),
      );
      return report.success;
    } finally {
      XdRemuxFFI.progressEnd(_handle);
      _handle = 0;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel();
    _frame?.dispose();
    super.dispose();
  }
}
