import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import '../platform_x.dart';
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
const _hdrKinds = {'iso', 'apple', 'uhdr', 'lhdr', 'uhdr-jpeg'};

/// One display-sized photo. Native views share the same decoded image on the
/// detail card and in the viewer. Other backends keep a single SDR frame.
class PreviewFrame {
  PreviewFrame({
    required this.width,
    required this.height,
    this.nativeId,
    this.image,
    this.displayHdr = false,
    bool hasGainMap = false,
  }) : _hasGainMap = hasGainMap;

  final int width;
  final int height;
  final int? nativeId;
  final ui.Image? image;
  final bool displayHdr;
  bool _hasGainMap;
  bool? _enhanced;

  bool get hasGainMap => _hasGainMap;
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
  if (PlatformX.isMobile || Platform.isMacOS) {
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

// Keep the isolate payload independent of the native frame and the session.
Future<Map<String, Object>?> _readGainMap(String path, int width, int height) =>
    Isolate.run(() {
      final gain = XdRemuxFFI.previewGainMap(path, width, height);
      if (gain != null && PlatformX.isOhos) {
        // ImageKit's auxiliary-picture constructor takes BGRA bytes.
        final bytes = gain.remove('rgba')! as Uint8List;
        for (var i = 0; i < bytes.length; i += 4) {
          final red = bytes[i];
          bytes[i] = bytes[i + 2];
          bytes[i + 2] = red;
        }
        gain['bgra'] = bytes;
      }
      return gain;
    });

class _PageDecode {
  _PageDecode(this.request);

  final PreviewRequest request;
  late final Future<PreviewFrame?> result;
  bool discarded = false;

  void discard() {
    discarded = true;
    unawaited(result.then((frame) => frame?.dispose()));
  }
}

/// Native decoding is independent of fallback conversions, which can only
/// stop between the core's export stages.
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
  Future<void>? _fallback;
  _PageDecode? _turn;
  _PageDecode? _prefetch;
  final _neighbors = <PreviewRequest, PreviewFrame?>{};
  bool _viewerHdr = false;

  @visibleForTesting
  Future<void>? get pendingFallbackForTesting => _fallback;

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
    return frame.hasGainMap || _hdrKinds.contains(_request?.hdrKind);
  }

  /// Share nearby HDR frames while paging. Only Android needs an explicit
  /// HDR window lease. ArkUI manages the range of each image independently.
  void updateViewer(
    List<QueueItem>? items, {
    int index = 0,
    bool fullscreen = true,
  }) {
    final active = items != null && !_disposed;
    final hdr =
        active &&
        fullscreen &&
        (_frame?.isHdr == true ||
            (_viewerHdr &&
                (loading || rendering) &&
                _request?.hdrKind != 'sdr'));
    if (hdr != _viewerHdr) {
      _viewerHdr = hdr;
      if (!PlatformX.isOhos) {
        unawaited(_channel.invokeMethod<void>('viewerHdr', hdr));
      }
    }
    // The detail card primes just the next page. Once fullscreen, keep a
    // sliding window of three including the current page, even at an edge.
    final targets = active && (hdr || _frame?.isHdr == true)
        ? [index + 1, index - 1, index + 2, index - 2]
              .where((i) => i >= 0 && i < items.length)
              .take(fullscreen ? 2 : 1)
              .map((i) => previewRequestFor(items[i]))
              .where(
                (r) =>
                    r.id != itemId &&
                    !r.running &&
                    (_hdrKinds.contains(r.hdrKind) || r.output != null),
              )
              .toList()
        : const <PreviewRequest>[];
    _neighbors.removeWhere((request, frame) {
      if (targets.contains(request)) return false;
      frame?.dispose();
      return true;
    });
    if (_prefetch != null && !targets.contains(_prefetch!.request)) {
      _prefetch!.discard();
      _prefetch = null;
    }
    if (loading || rendering || _turn != null || _prefetch != null) return;
    for (final request in targets) {
      if (_neighbors.containsKey(request)) continue;
      final page = _prefetch = _PageDecode(request);
      page.result = _readNeighbor(page);
      unawaited(
        page.result.then((frame) {
          if (_prefetch != page) return; // Selected or discarded in flight.
          _prefetch = null;
          if (frame != null && !frame.isHdr) frame.dispose();
          _neighbors[request] = frame?.isHdr == true ? frame : null;
          notifyListeners();
        }),
      );
      break;
    }
  }

  PreviewFrame? neighbor(QueueItem item) => _neighbors[previewRequestFor(item)];

  // Prepare at most one neighbor at a time. Expensive file conversion is
  // reserved for a selected photo, never a speculative page.
  Future<PreviewFrame?> _readNeighbor(_PageDecode page) async {
    final request = page.request;
    final path = request.output ?? request.input;
    final frame = await _read(path);
    if (!page.discarded &&
        frame != null &&
        frame.displayHdr &&
        frame.nativeId != null &&
        !frame.isHdr &&
        _canEnhance(request, path)) {
      await _attachGainMap(path, frame, () => !page.discarded);
    }
    return frame;
  }

  /// Start one decode once the drag crosses the paging threshold. The
  /// outgoing frame and selection stay intact until the page settles.
  void beginPageTurn(QueueItem item) {
    if (_disposed || _busy || _pending || _turn != null || itemId == item.id) {
      return;
    }
    final request = previewRequestFor(item);
    if (_neighbors[request] != null || _prefetch?.request == request) return;
    _turn = _PageDecode(request)
      ..result = _read(request.output ?? request.input);
  }

  void discardPageTurn() {
    _turn?.discard();
    _turn = null;
  }

  void select(PreviewRequest request) {
    if (_request == request) return;
    _cancel();
    if (_turn?.request != request) discardPageTurn();
    if (_prefetch?.request == request) {
      _turn = _prefetch;
      _prefetch = null;
    }
    final ready = _neighbors.remove(request);
    if (_viewerHdr &&
        itemId != request.id &&
        _frame?.isHdr == true &&
        !outputUnavailable &&
        !_request!.running) {
      _neighbors[_request!] = _frame;
      _frame = null;
    }
    if (request.id != itemId || request.input != _request?.input) {
      _replace(null, PreviewRole.source);
    }
    _request = request;
    outputUnavailable = false;
    _revision++;
    if (ready != null) {
      loading = false;
      _replace(ready, _roleFor(request, request.output == null, ready));
      notifyListeners();
      return;
    }
    loading = true;
    _pending = true;
    // Coalesce changes in the same event before submitting native work.
    scheduleMicrotask(_pump);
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
          loading = false;
          notifyListeners();
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _load(PreviewRequest request, int revision) async {
    var path = request.output ?? request.input;
    final turn = _turn;
    _turn = null;
    var next = await (turn?.result ?? _read(path));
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
    final targetRole = _roleFor(request, source, next);
    _replace(next, targetRole);
    if (next == null || !next.displayHdr || next.isHdr || request.running) {
      return;
    }

    if (!_canEnhance(request, path)) return;
    rendering = true;
    final role = source ? PreviewRole.hdrPreview : targetRole;
    unawaited(_enhance(path, next, role, revision));
  }

  PreviewRole _roleFor(
    PreviewRequest request,
    bool source,
    PreviewFrame? frame,
  ) {
    if (!source) {
      return request.previous ? PreviewRole.previous : PreviewRole.output;
    }
    return frame?._enhanced == true
        ? PreviewRole.hdrPreview
        : PreviewRole.source;
  }

  bool _canEnhance(PreviewRequest request, String path) {
    final source = path == request.input;
    final proXdr = request.hdrKind == 'uhdr' || request.hdrKind == 'lhdr';
    if (PlatformX.isOhos) return _hdrKinds.contains(request.hdrKind);
    final androidHeic =
        Platform.isAndroid &&
        RegExp(r'\.hei[cf]$', caseSensitive: false).hasMatch(path) &&
        (!source || request.hdrKind == 'iso' || request.hdrKind == 'apple');
    return (source && proXdr) || androidHeic;
  }

  Future<void> _enhance(
    String path,
    PreviewFrame base,
    PreviewRole role,
    int revision,
  ) async {
    try {
      if ((Platform.isAndroid || PlatformX.isOhos) &&
          base.nativeId != null &&
          base._enhanced == null &&
          await _attachGainMap(path, base, () => _current(revision))) {
        if (_current(revision)) {
          this.role = role;
        }
        return;
      }

      // Only a second full conversion needs to wait for the old one. A
      // newly selected original or result can already be on screen.
      final active = _fallback;
      if (active != null) await active;
      if (!_current(revision)) return;
      final task = _renderTemporary(path, role, revision);
      _fallback = task;
      await task;
      if (_fallback == task) _fallback = null;
    } finally {
      if (_current(revision)) {
        rendering = false;
        notifyListeners();
      }
    }
  }

  Future<bool> _attachGainMap(
    String path,
    PreviewFrame base,
    bool Function() active,
  ) async {
    try {
      base._enhanced = false;
      final gain = await _readGainMap(path, base.width, base.height);
      if (gain == null || !active()) return false;
      base._hasGainMap =
          await _channel.invokeMethod<bool>('attachGainMap', {
            'id': base.nativeId,
            ...gain,
          }) ==
          true;
      base._enhanced = base._hasGainMap;
      return base._hasGainMap;
    } catch (error) {
      debugPrint('Native gain map: $error');
      return false;
    }
  }

  Future<void> _renderTemporary(
    String path,
    PreviewRole role,
    int revision,
  ) async {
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
      hdr._enhanced = true;
      _replace(hdr, role);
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
    updateViewer(null);
    _cancel();
    discardPageTurn();
    _frame?.dispose();
    super.dispose();
  }
}
