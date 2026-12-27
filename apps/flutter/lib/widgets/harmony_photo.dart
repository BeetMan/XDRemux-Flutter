import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../services/photo_preview.dart';

/// ArkUI owns the HDR surface beneath Flutter. Only the fitted photo is
/// transparent, so Flutter still clips the frame, menus and page transitions.
class HarmonyPhoto extends LeafRenderObjectWidget {
  const HarmonyPhoto({super.key, required this.id});

  final int id;

  @override
  RenderBox createRenderObject(BuildContext context) => _PhotoBox(id);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _PhotoBox).id = id;
  }
}

class _PhotoBox extends RenderBox {
  _PhotoBox(this._id);

  static const _channel = MethodChannel(photoPreviewViewType);
  static int _sequence = 0;
  final int _surface = ++_sequence;
  int _id;
  Rect? _last;
  VoidCallback? _stop;

  set id(int value) {
    if (_id == value) return;
    _id = value;
    _last = null;
    markNeedsPaint();
  }

  @override
  void performLayout() => size = constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.canvas.drawRect(
      offset & size,
      Paint()..blendMode = BlendMode.clear,
    );
    context.setWillChangeHint();
    _stop?.call();
    _stop = context.addCompositionCallback(_place);
  }

  // Retained layers can move without repainting during a scroll or pinch.
  void _place(Layer layer) {
    if (!attached || !layer.attached) return _hide();
    final bounds = MatrixUtils.transformRect(
      getTransformTo(null),
      Offset.zero & size,
    );
    if (_last == bounds) return;
    _last = bounds;
    unawaited(
      _channel.invokeMethod<void>('place', {
        'id': _id,
        'surface': _surface,
        'x': bounds.left,
        'y': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
      }),
    );
  }

  void _hide() {
    if (_last == null) return;
    _last = null;
    unawaited(_channel.invokeMethod<void>('hide', _surface));
  }

  @override
  void detach() {
    _stop?.call();
    _stop = null;
    _hide();
    super.detach();
  }
}
