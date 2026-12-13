import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'page_stub.dart' if (dart.library.js_interop) 'page_web.dart' as page;

/// Lets the soft-keyboard primer tell, inside a capture-phase touch,
/// whether the touch lands on this child, so it can focus the proxy
/// without waiting for Dart `onTap` (and without walking event.target,
/// which on a real iPhone is the Flutter glass pane, not a labelled
/// semantics node).
///
/// The answer is worked out at touch time from the current layout, not
/// from a rect saved when this box last painted. A saved rect went
/// stale: a scrolled list (each child sits behind a repaint boundary,
/// so scrolling never repaints it) or a route pushed on top (which
/// does not repaint the one below) left the old rect behind. Taps on
/// the moved control then missed (no keyboard on iOS), and taps where
/// it used to be raised the number pad for nothing.
///
/// A touch only counts if it would reach this child: a hotspot covered
/// by another route (the Transactions overlay over the timeline FAB,
/// for example) never primes, since the primer cannot see Flutter
/// z-order and a tap on the list over the FAB would otherwise raise
/// the decimal pad with nothing to type into.
class KbHotspot extends SingleChildRenderObjectWidget {
  const KbHotspot({
    super.key,
    required this.id,
    required this.kind,
    required Widget child,
  }) : super(child: child);

  /// Stable id (`panel-new-event`, `add-event-fab`, …).
  final String id;

  /// `decimal` (amount) or `text` (name).
  final String kind;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return RenderKbHotspot(id: id, kind: kind);
  }

  @override
  void updateRenderObject(BuildContext context, RenderKbHotspot renderObject) {
    renderObject
      ..id = id
      ..kind = kind;
  }
}

class RenderKbHotspot extends RenderProxyBox {
  RenderKbHotspot({required String id, required String kind})
    : _id = id,
      _kind = kind;

  /// Touch slop around the box, in logical pixels.
  static const double touchSlop = 12;

  String _id;
  String get id => _id;
  set id(String value) {
    if (_id == value) return;
    page.unregisterKbHotspot(_id);
    _id = value;
    _publish();
  }

  String _kind;
  String get kind => _kind;
  set kind(String value) {
    if (_kind == value) return;
    _kind = value;
    _publish();
  }

  var _scheduled = false;

  void _publish() {
    if (_scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      _publishNow();
    });
  }

  void _publishNow() {
    if (!attached || !hasSize || size.isEmpty) {
      page.unregisterKbHotspot(_id);
      return;
    }
    page.registerKbHotspot(id: _id, kind: _kind, hitArea: hitArea);
  }

  /// This box's on-screen area if a touch at view point ([x], [y])
  /// would land on it now, else null.
  ///
  /// The point must be within the box (plus [touchSlop]), and the
  /// front-most thing a hit test finds there must be this box, inside
  /// it, or one of its ancestors (the padding of the button it labels,
  /// say). Anything else in front (an overlay, a barrier, a
  /// neighbouring control) means the touch is not ours.
  double? hitArea(double x, double y) {
    if (!attached || !hasSize || size.isEmpty) return null;
    final rect = MatrixUtils.transformRect(
      getTransformTo(null),
      Offset.zero & size,
    );
    final point = Offset(x, y);
    if (!rect.inflate(touchSlop).contains(point)) return null;
    final view = _view();
    if (view == null) return null;
    final result = BoxHitTestResult();
    view.hitTest(result, position: point);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is! RenderObject) continue;
      final ours = _isOrUnder(target, this) || _isOrUnder(this, target);
      return ours ? rect.width * rect.height : null;
    }
    return null;
  }

  RenderView? _view() {
    for (RenderObject? n = this; n != null; n = n.parent) {
      if (n is RenderView) return n;
    }
    return null;
  }

  static bool _isOrUnder(RenderObject node, RenderObject ancestor) {
    for (RenderObject? n = node; n != null; n = n.parent) {
      if (identical(n, ancestor)) return true;
    }
    return false;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    _publish();
  }

  @override
  void detach() {
    page.unregisterKbHotspot(_id);
    super.detach();
  }
}
