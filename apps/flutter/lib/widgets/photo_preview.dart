import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../platform_x.dart';
import '../services/photo_preview.dart';
import '../ui/primitives/coloros_chip.dart';
import 'harmony_photo.dart';
import 'queue_photo_thumbnail.dart';

/// Size the card around the oriented photo, leaving room for the controls
/// below it. Only very narrow strips and panoramas need a larger tap target.
Size previewCardSize(double aspect, Size space, {bool sideBySide = false}) {
  final ratio = aspect.isFinite && aspect > 0 ? aspect : 4 / 3;
  final limit = sideBySide ? space.height : math.max(320.0, space.height * .7);
  final height = math.min(space.width / ratio, limit);
  return Size(
    math.max(math.min(160, space.width), math.min(height * ratio, space.width)),
    math.max(math.min(120, limit), height),
  );
}

// Read the wall image's oriented dimensions from Flutter's warm image cache
// before the flight measures its destination. Never decode a second copy.
double? _wallAspect(QueueItem item) {
  final bytes =
      QueuePhotoThumbnail.cache[previewOutputPath(item)] ??
      QueuePhotoThumbnail.cache[item.inputPath];
  if (bytes == null) return null;
  final image = MemoryImage(bytes);
  if (!PaintingBinding.instance.imageCache.containsKey(image)) return null;
  double? ratio;
  final dimensions = ImageStreamListener((info, _) {
    ratio = info.image.width / info.image.height;
    info.dispose();
  });
  image.resolve(ImageConfiguration.empty)
    ..addListener(dimensions)
    ..removeListener(dimensions);
  return ratio;
}

String previewTitle(
  PhotoPreviewController controller, {
  bool includeRange = true,
}) {
  if (controller.outputUnavailable) {
    return t('成品不可用 · 原图', 'Result unavailable · Original');
  }
  if (controller.frame == null) {
    return controller.loading ? t('预览', 'Preview') : t('缩略图', 'Thumbnail');
  }
  final hdr = includeRange && controller.frame!.isHdr;
  return switch (controller.role) {
    PreviewRole.output => hdr ? t('HDR 输出', 'HDR output') : t('转换成品', 'Result'),
    PreviewRole.previous => t('上次成品', 'Previous result'),
    PreviewRole.hdrPreview =>
      hdr ? t('HDR 预览', 'HDR preview') : t('原片预览', 'Source preview'),
    PreviewRole.source =>
      hdr ? t('原图（HDR）', 'HDR original') : t('原图', 'Original'),
  };
}

/// The native view only paints pixels. Flutter owns gestures, navigation,
/// and the caption outside the photo.
class PreviewPixels extends StatelessWidget {
  const PreviewPixels({
    super.key,
    required this.item,
    this.frame,
    this.useOutput = true,
  });

  final QueueItem item;
  final PreviewFrame? frame;
  final bool useOutput;

  @override
  Widget build(BuildContext context) {
    final preview = frame;
    if (preview?.image != null) {
      return RawImage(image: preview!.image, fit: BoxFit.contain);
    }
    final id = preview?.nativeId;
    if (PlatformX.isOhos && id != null) {
      return Center(
        child: AspectRatio(
          aspectRatio: preview!.aspect,
          child: HarmonyPhoto(id: id),
        ),
      );
    }
    final output = useOutput ? previewOutputPath(item) : null;
    return Stack(
      fit: StackFit.expand,
      children: [
        QueuePhotoThumbnail(
          inputPath: item.inputPath,
          outputPath: output,
          isConverted: output != null,
          showToggle: false,
          fit: BoxFit.contain,
        ),
        if (id != null)
          IgnorePointer(
            child: _NativePhoto(key: ValueKey(id), id: id),
          ),
      ],
    );
  }
}

class _NativePhoto extends StatelessWidget {
  const _NativePhoto({super.key, required this.id});
  final int id;

  @override
  Widget build(BuildContext context) {
    const codec = StandardMessageCodec();
    if (Platform.isAndroid) {
      // Hybrid composition keeps the gain map on the window's HDR canvas.
      // A texture-backed platform view would flatten it before composition.
      return PlatformViewLink(
        viewType: photoPreviewViewType,
        surfaceFactory: (context, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const {},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
        onCreatePlatformView: (params) =>
            PlatformViewsService.initExpensiveAndroidView(
                id: params.id,
                viewType: params.viewType,
                layoutDirection: Directionality.of(context),
                creationParams: id,
                creationParamsCodec: codec,
              )
              ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
              ..create(),
      );
    }
    if (Platform.isIOS) {
      return UiKitView(
        viewType: photoPreviewViewType,
        creationParams: id,
        creationParamsCodec: codec,
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      );
    }
    return AppKitView(
      viewType: photoPreviewViewType,
      creationParams: id,
      creationParamsCodec: codec,
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
    );
  }
}

/// The press recognizer competes with the list's vertical drag and the
/// viewer's pinch. Moving before the hold delay never switches to SDR.
class PhotoRangeHold extends StatefulWidget {
  const PhotoRangeHold({
    super.key,
    required this.frame,
    required this.child,
    required this.builder,
  });

  final PreviewFrame? frame;
  final Widget child;
  final Widget Function(Widget photo, bool comparing) builder;

  @override
  State<PhotoRangeHold> createState() => _PhotoRangeHoldState();
}

class _PhotoRangeHoldState extends State<PhotoRangeHold> {
  bool _sdr = false;

  void _hold(bool value) {
    if (_sdr == value || widget.frame?.isHdr != true) return;
    widget.frame!.compare(value);
    setState(() => _sdr = value);
    HapticFeedback.selectionClick();
  }

  @override
  void didUpdateWidget(PhotoRangeHold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.frame != oldWidget.frame) {
      if (_sdr) oldWidget.frame?.compare(false);
      _sdr = false;
    }
  }

  @override
  void dispose() {
    if (_sdr) widget.frame?.compare(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hdr = widget.frame?.isHdr == true;
    final photo = RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      // Changing this flag inserts/removes a render object above the PageView
      // and resets it to its initial page while the next frame decodes.
      excludeFromSemantics: true,
      gestures: {
        LongPressGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(
                duration: const Duration(milliseconds: 250),
              ),
              (hold) {
                hold.onLongPressStart = (_) => _hold(true);
                hold.onLongPressEnd = (_) => _hold(false);
                hold.onLongPressCancel = () => _hold(false);
              },
            ),
      },
      child: Listener(
        onPointerCancel: (_) => _hold(false),
        child: widget.child,
      ),
    );
    return widget.builder(
      Semantics(onLongPress: hdr ? () => _hold(!_sdr) : null, child: photo),
      _sdr,
    );
  }
}

/// Keep labels outside the pixels, including camera frames and watermarks.
class PreviewCaption extends StatelessWidget {
  const PreviewCaption({
    super.key,
    required this.controller,
    required this.comparing,
  });

  final PhotoPreviewController controller;
  final bool comparing;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hdr = controller.frame?.isHdr == true;
    var title = previewTitle(controller, includeRange: false);
    if (controller.rendering) {
      title = t('正在生成 HDR 预览…', 'Rendering HDR preview…');
    } else if (controller.showingSdr) {
      title = t('$title · 当前显示 SDR', '$title · SDR display');
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Flexible(
          child: Text(
            title,
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
            style: Theme.of(
              context,
            ).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
          ),
        ),
        if (hdr) ...[
          const SizedBox(width: 8),
          ColorOsChip(
            comparing ? 'SDR' : 'HDR',
            color: comparing ? colors.primary : colors.onSurface,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              comparing
                  ? t('松开恢复', 'Release to restore')
                  : t('按住查看 SDR', 'Hold for SDR'),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
        ],
      ],
    );
  }
}

class PhotoPreviewCard extends StatelessWidget {
  const PhotoPreviewCard({
    super.key,
    required this.controller,
    required this.item,
    required this.openViewer,
    required this.availableHeight,
    this.frameKey,
    this.hide = false,
    this.sideBySide = false,
  });

  final PhotoPreviewController controller;
  final QueueItem item;
  final VoidCallback openViewer;
  final double availableHeight;
  final Key? frameKey;
  final bool hide;
  final bool sideBySide;

  @override
  Widget build(BuildContext context) {
    // The overlay silences entries behind opaque routes. A translucent
    // options menu still shows this photo and needs its native HDR view.
    final visible = !hide && TickerMode.valuesOf(context).enabled;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final frame = controller.frame;
        return Opacity(
          opacity: hide ? 0 : 1,
          child: PhotoRangeHold(
            frame: visible ? frame : null,
            builder: (photo, comparing) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: photo),
                const SizedBox(height: 8),
                PreviewCaption(controller: controller, comparing: comparing),
              ],
            ),
            child: LayoutBuilder(
              builder: (context, box) {
                final size = previewCardSize(
                  frame?.aspect ?? _wallAspect(item) ?? 4 / 3,
                  Size(box.maxWidth, math.min(availableHeight, box.maxHeight)),
                  sideBySide: sideBySide,
                );
                return Center(
                  heightFactor: 1,
                  child: ClipRRect(
                    key: frameKey,
                    borderRadius: BorderRadius.circular(16),
                    child: SizedBox.fromSize(
                      size: size,
                      child: Semantics(
                        button: true,
                        label: '${item.fileName} · ${previewTitle(controller)}',
                        hint: frame?.isHdr == true
                            ? t(
                                '轻点全屏查看，按住显示 SDR 效果',
                                'Tap to view full screen, hold for SDR',
                              )
                            : t('轻点全屏查看', 'Tap to view full screen'),
                        onTap: openViewer,
                        child: GestureDetector(
                          key: const Key('photo-preview-open'),
                          excludeFromSemantics: true,
                          behavior: HitTestBehavior.opaque,
                          onTap: openViewer,
                          child: PreviewPixels(
                            item: item,
                            frame: visible ? frame : null,
                            useOutput: !controller.outputUnavailable,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}
