import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show DragStartBehavior;
// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../platform_x.dart';
import '../services/photo_preview.dart';
import '../ui/material/frosted_surface.dart';
import '../ui/theme/coloros_theme.dart';
import 'photo_preview.dart';

/// The detail session owns the decode, including any HDR render in progress.
/// Android can draw a prepared HDR neighbor before the selection changes.
class PhotoViewer extends StatefulWidget {
  const PhotoViewer({
    super.key,
    required this.items,
    required this.initialIndex,
    required this.preview,
    required this.onChanged,
  });

  final List<QueueItem> items;
  final int initialIndex;
  final PhotoPreviewController preview;
  final ValueChanged<QueueItem> onChanged;

  @override
  State<PhotoViewer> createState() => _PhotoViewerState();
}

enum _Gesture { page, dismiss, zoom }

class _PhotoViewerState extends State<PhotoViewer> {
  static const _pageThreshold = .18;
  late int _index = widget.initialIndex;
  late final _pages = PageController(initialPage: _index);
  final _theme = colorOsTheme(Brightness.dark);
  bool _settling = false;
  bool _controls = true;
  Size _viewport = Size.zero;
  Offset _doubleTap = Offset.zero;
  _Gesture? _gesture;
  Offset _start = Offset.zero;
  Offset _startPan = Offset.zero;
  double _startScale = 1;
  double _scale = 1;
  Offset _pan = Offset.zero;
  double _pull = 0;
  final _transform = ValueNotifier((
    matrix: Matrix4.identity(),
    animate: false,
  ));

  Duration get _duration => MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 180);

  @override
  void dispose() {
    widget.preview.discardPageTurn();
    _transform.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _close() {
    if (ModalRoute.isCurrentOf(context) == true) Navigator.of(context).pop();
  }

  // Keep per-frame drag updates off the page builder, native image and glass.
  void _move({bool animate = false}) {
    _transform.value = (
      matrix: Matrix4.identity()
        ..translateByDouble(_pan.dx, _pan.dy + _pull, 0, 1)
        ..scaleByDouble(_scale, _scale, 1, 1),
      animate: animate,
    );
  }

  void _reset({bool animate = false}) {
    _scale = 1;
    _pan = Offset.zero;
    _pull = 0;
    _gesture = null;
    _move(animate: animate);
  }

  Future<void> _go(int delta) async {
    if (_settling) return;
    final target = (_index + delta).clamp(0, widget.items.length - 1);
    if (target == _index) widget.preview.discardPageTurn();
    _settling = true;
    final duration = _duration;
    if (duration == Duration.zero) {
      _pages.jumpToPage(target);
    } else {
      if (target != _index) widget.preview.beginPageTurn(widget.items[target]);
      await _pages.animateToPage(
        target,
        duration: duration,
        curve: Curves.easeOutCubic,
      );
    }
    if (!mounted) return;
    _settling = false;
    if (ModalRoute.isCurrentOf(context) == false) {
      widget.preview.discardPageTurn();
      return;
    }
    if (target == _index) return;
    setState(() {
      _index = target;
      _reset();
    });
    widget.onChanged(widget.items[target]);
  }

  Offset _bounded(Offset pan, double scale) {
    final frame = widget.preview.frame;
    final fitted = frame == null
        ? _viewport
        : applyBoxFit(
            BoxFit.contain,
            Size(frame.width.toDouble(), frame.height.toDouble()),
            _viewport,
          ).destination;
    final x = math.max(0.0, (fitted.width * scale - _viewport.width) / 2);
    final y = math.max(0.0, (fitted.height * scale - _viewport.height) / 2);
    return Offset(pan.dx.clamp(-x, x), pan.dy.clamp(-y, y));
  }

  void _toggleZoom() {
    if (_settling) return;
    if (_scale > 1) return _reset(animate: true);
    _scale = 2.5;
    final anchor = _doubleTap - _viewport.center(Offset.zero);
    _pan = _bounded(anchor * (1 - _scale), _scale);
    _move(animate: true);
  }

  // One scale recognizer chooses the axis once. At fitted size a drag moves
  // the page or pulls down. A pinch or a magnified photo always owns the pan.
  void _begin(ScaleStartDetails details) {
    _start = details.localFocalPoint;
    _startPan = _pan;
    _startScale = _scale;
    _gesture = details.pointerCount > 1 || _scale > 1 ? _Gesture.zoom : null;
  }

  void _update(ScaleUpdateDetails details) {
    if (_settling) return;
    final point = details.localFocalPoint;
    final drag = point - _start;
    if (details.pointerCount > 1 || details.scale != 1) {
      _gesture = _Gesture.zoom;
    }
    if (_gesture == null && drag.distance < 2) return;
    _gesture ??= drag.dx.abs() > drag.dy.abs()
        ? _Gesture.page
        : _Gesture.dismiss;
    switch (_gesture!) {
      case _Gesture.zoom:
        final center = _viewport.center(Offset.zero);
        final anchor = _start - center - _startPan;
        _scale = (_startScale * details.scale).clamp(1.0, 8.0);
        _pan = _bounded(
          point - center - anchor * (_scale / _startScale),
          _scale,
        );
        _move();
      case _Gesture.page:
        final width = _pages.position.viewportDimension;
        final page = (_index - drag.dx / width).clamp(
          0.0,
          widget.items.length - 1.0,
        );
        _pages.jumpTo(page * width);
        final distance = page - _index;
        if (distance.abs() >= _pageThreshold) {
          widget.preview.beginPageTurn(
            widget.items[_index + distance.sign.toInt()],
          );
        }
      case _Gesture.dismiss:
        _pull = math.max(0, drag.dy);
        _move();
    }
  }

  void _end(ScaleEndDetails details) {
    if (_settling) return;
    final velocity = details.velocity.pixelsPerSecond;
    if (_gesture == _Gesture.page) {
      final distance = _pages.page! - _index;
      final step = distance.abs() >= _pageThreshold
          ? distance.sign.toInt()
          : velocity.dx.abs() > 550
          ? -velocity.dx.sign.toInt()
          : 0;
      unawaited(_go(step));
    } else if (_gesture == _Gesture.dismiss) {
      if (_pull > 90 || (_pull > 30 && velocity.dy > 700)) {
        _close();
      } else {
        _pull = 0;
        _move(animate: true);
      }
    }
    _gesture = null;
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _close();
    } else if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      unawaited(_go(-1));
    } else if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      unawaited(_go(1));
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Widget _button(IconData icon, String label, VoidCallback? action) =>
      IconButton(
        style: IconButton.styleFrom(
          minimumSize: const Size.square(48),
          foregroundColor: Colors.white,
          backgroundColor: const Color(0xB12A2A2A),
          disabledForegroundColor: Colors.white38,
          disabledBackgroundColor: Colors.white12,
        ),
        icon: Icon(icon),
        tooltip: label,
        onPressed: action,
      );

  Widget _navigation() {
    final multiple = widget.items.length > 1;
    final preview = widget.preview;
    return SafeArea(
      minimum: const EdgeInsets.all(12),
      child: Stack(
        children: [
          Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 52),
              child: IgnorePointer(
                child: FrostedSurface(
                  radius: 26,
                  child: ColoredBox(
                    color: Colors.black54,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            widget.items[_index].fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                          if (multiple)
                            Text(
                              '${_index + 1} / ${widget.items.length}',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.topLeft,
            child: _button(Icons.close, t('关闭', 'Close'), _close),
          ),
          if (multiple && PlatformX.isDesktop) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: _button(
                Icons.chevron_left,
                t('上一张', 'Previous photo'),
                _index == 0 ? null : () => _go(-1),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: _button(
                Icons.chevron_right,
                t('下一张', 'Next photo'),
                _index == widget.items.length - 1 ? null : () => _go(1),
              ),
            ),
          ],
          Align(
            alignment: Alignment.bottomLeft,
            child: IgnorePointer(
              child: Padding(
                padding: const EdgeInsets.only(right: 96),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    PreviewBadge(controller: preview),
                    if (preview.frame?.isHdr == true)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          t('按住查看 SDR', 'Hold for SDR'),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            shadows: [
                              Shadow(color: Colors.black, blurRadius: 4),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _photo(BuildContext context, int index) {
    final item = widget.items[index];
    final preview = widget.preview;
    final current = index == _index;
    final frame = current ? preview.frame : preview.neighbor(item);
    if (!current && frame == null) return PreviewPixels(item: item);
    return ClipRect(
      child: ValueListenableBuilder(
        valueListenable: _transform,
        builder: (context, transform, pixels) => AnimatedContainer(
          key: const Key('photo-zoom'),
          duration: transform.animate ? _duration : Duration.zero,
          curve: Curves.easeOutCubic,
          transformAlignment: Alignment.center,
          transform: current ? transform.matrix : Matrix4.identity(),
          child: pixels,
        ),
        child: PreviewPixels(
          item: item,
          frame: frame,
          useOutput: !current || !preview.outputUnavailable,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final statusHeight = MediaQuery.viewPaddingOf(context).top;
    if (_viewport != size) {
      _viewport = size;
      _reset();
    }
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: colorOsSystemBars(Brightness.dark),
      child: Theme(
        data: _theme,
        child: Material(
          color: Colors.black,
          child: Focus(
            autofocus: true,
            onKeyEvent: _key,
            child: ListenableBuilder(
              listenable: widget.preview,
              builder: (context, _) => Stack(
                fit: StackFit.expand,
                children: [
                  PhotoRangeHold(
                    frame: widget.preview.frame,
                    showBadge: _controls,
                    fullscreen: true,
                    child: GestureDetector(
                      key: const Key('photo-viewer'),
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onTap: () => setState(() => _controls = !_controls),
                      onDoubleTapDown: (details) =>
                          _doubleTap = details.localPosition,
                      onDoubleTap: _toggleZoom,
                      onScaleStart: _begin,
                      onScaleUpdate: _update,
                      onScaleEnd: _end,
                      child: PageView.builder(
                        controller: _pages,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: widget.items.length,
                        itemBuilder: _photo,
                      ),
                    ),
                  ),
                  if (_controls)
                    const IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black54,
                              Colors.transparent,
                              Colors.transparent,
                              Colors.black45,
                            ],
                            stops: [0, .19, .84, 1],
                          ),
                        ),
                      ),
                    ),
                  if (statusHeight > 0)
                    // A magnified sky can fill the space behind the white
                    // system icons even with all viewer controls hidden.
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      height: statusHeight + 20,
                      child: IgnorePointer(
                        key: const Key('photo-status-shade'),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: const [
                                Color(0xEB000000),
                                Color(0xDE000000),
                                Colors.transparent,
                              ],
                              stops: [
                                0,
                                statusHeight * .7 / (statusHeight + 20),
                                1,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (_controls) _navigation(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
