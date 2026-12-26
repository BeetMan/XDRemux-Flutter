import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/xdremux_service.dart';

class QueuePhotoThumbnail extends StatefulWidget {
  static final Map<String, Uint8List?> cache = {};

  @visibleForTesting
  static bool debugForceShowToggle = false;

  static void invalidate(String path) {
    cache.remove(path);
  }

  static String visiblePath({
    required String inputPath,
    String? outputPath,
    required bool isConverted,
    bool showOutput = true,
  }) {
    final out = outputPath;
    if (isConverted &&
        showOutput &&
        out != null &&
        out.isNotEmpty &&
        File(out).existsSync()) {
      return out;
    }
    return inputPath;
  }

  final String inputPath;
  final String? outputPath;
  final BoxFit fit;
  final bool showToggle;
  final bool isConverted;

  const QueuePhotoThumbnail({
    super.key,
    required this.inputPath,
    this.outputPath,
    this.showToggle = true,
    this.fit = BoxFit.cover,
    this.isConverted = false,
  });

  @override
  State<QueuePhotoThumbnail> createState() => QueuePhotoThumbnailState();
}

class QueuePhotoThumbnailState extends State<QueuePhotoThumbnail> {
  bool _showOutput = true;
  Future<Uint8List?>? _thumbFuture;
  Uint8List? _lastThumb;
  String? _loadedPath;

  bool get showingOutput => _showOutput;

  String get displayPath => _displayPath;

  Uint8List? get visibleBytes {
    final path = _displayPath;
    if (_loadedPath == path && _lastThumb != null) return _lastThumb;
    return QueuePhotoThumbnail.cache[path];
  }

  void _syncThumbRequest() {
    final path = _displayPath;
    if (_loadedPath == path && _thumbFuture != null) return;
    _loadedPath = path;
    _lastThumb = QueuePhotoThumbnail.cache[path];
    _thumbFuture = QueuePhotoThumbnail.cache.containsKey(path)
        ? Future.value(QueuePhotoThumbnail.cache[path])
        : XdRemuxService.getThumbnail(path, maxPixelSize: 512).then((thumb) {
            QueuePhotoThumbnail.cache[path] = thumb;
            return thumb;
          });
  }

  @override
  void didUpdateWidget(QueuePhotoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inputPath != widget.inputPath ||
        oldWidget.outputPath != widget.outputPath ||
        oldWidget.isConverted != widget.isConverted) {
      _thumbFuture = null;
      _lastThumb = null;
      _loadedPath = null;
    }
  }

  String get _displayPath => QueuePhotoThumbnail.visiblePath(
    inputPath: widget.inputPath,
    outputPath: widget.outputPath,
    isConverted: widget.isConverted,
    showOutput: _showOutput,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = _displayPath;
    _syncThumbRequest();
    final hasOutput =
        widget.isConverted &&
        widget.outputPath != null &&
        widget.outputPath!.isNotEmpty &&
        File(widget.outputPath!).existsSync();

    return Stack(
      fit: StackFit.expand,
      children: [
        FutureBuilder<Uint8List?>(
          key: ValueKey(path),
          initialData: _lastThumb,
          future: _thumbFuture,
          builder: (context, snapshot) {
            final data = snapshot.data;
            if (data != null) {
              _lastThumb = data;
              _loadedPath = path;
              return Image.memory(
                data,
                fit: widget.fit,
                width: double.infinity,
                height: double.infinity,
              );
            }
            return Container(
              color: theme.colorScheme.surfaceContainerHighest,
              child: const Center(
                child: Icon(Icons.photo, size: 32, color: Colors.grey),
              ),
            );
          },
        ),
        if ((Platform.isMacOS || QueuePhotoThumbnail.debugForceShowToggle) &&
            hasOutput &&
            widget.showToggle)
          Positioned(
            right: 6,
            bottom: 6,
            child: InkWell(
              onTap: () => setState(() {
                _showOutput = !_showOutput;
                _thumbFuture = null;
                _lastThumb = null;
                _loadedPath = null;
              }),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(180),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _showOutput ? Icons.hdr_on : Icons.photo_outlined,
                      size: 12,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _showOutput ? t('转换后', 'After') : t('源', 'Source'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
