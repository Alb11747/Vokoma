import 'dart:async';
import 'dart:math';
import 'dart:ui';

/// What the touch rules ask the player to do.
abstract interface class TouchActions {
  void toggleControls();

  /// Puts the controls back to how they were before the first tap of a
  /// double-tap.
  void undoToggle();

  /// One more jump. [first] is true for the double-tap that starts a series.
  void tapSeek({required bool forward, required bool first});
  void holdStart();
  void holdEnd();
  void zoom(ZoomState zoom);
}

/// Picture zoom: [scale] around the centre, then [offset] in screen pixels.
class ZoomState {
  const ZoomState([this.scale = 1, this.offset = Offset.zero]);

  static const none = ZoomState();
  final double scale;
  final Offset offset;

  @override
  bool operator ==(Object other) => other is ZoomState && other.scale == scale && other.offset == offset;
  @override
  int get hashCode => Object.hash(scale, offset);
  @override
  String toString() => 'ZoomState($scale, $offset)';
}

/// The touch rules of the player, from raw pointer events.
///
/// Flutter's own recognizers hold a tap back until no second one can follow.
/// Here every tap acts at once, and a second tap takes the first one back.
class TouchGestures {
  TouchGestures(this.actions);

  final TouchActions actions;

  /// The size of the touch area.
  Size size = Size.zero;

  static const holdDelay = Duration(milliseconds: 500);
  static const doubleTapTime = Duration(milliseconds: 300);

  /// How long after a jump one more tap still adds to it.
  static const seriesTime = Duration(milliseconds: 800);
  static const slop = 18.0;

  /// Pinching starts after the finger distance changed by this much.
  static const pinchThreshold = 0.15;
  static const maxZoom = 5.0;

  /// Below this the zoom returns to normal.
  static const minZoom = 1.1;

  ZoomState _zoom = ZoomState.none;
  final _pointers = <int, Offset>{};
  Offset? _down;
  Timer? _holdTimer;
  bool _holding = false;

  /// Whether the current touch can still be a tap.
  bool _tap = false;

  /// The side of the last tap, while another can join it.
  bool? _side;
  bool _inSeries = false;
  Timer? _seriesTimer;

  // The pinch in progress.
  double _startDistance = 0;
  Offset _lastFocus = Offset.zero;
  double? _pinchDistance;
  double _pinchScale = 1;

  void down(int pointer, Offset position) {
    _pointers[pointer] = position;
    if (_pointers.length == 1) {
      _down = position;
      _tap = true;
      _holdTimer = Timer(holdDelay, () {
        _tap = false;
        _holding = true;
        _endSeries();
        actions.holdStart();
      });
    } else {
      _cancelTouch();
      _startPinch();
    }
  }

  void move(int pointer, Offset position) {
    if (!_pointers.containsKey(pointer)) return;
    _pointers[pointer] = position;
    if (_pointers.length == 1) {
      if (_tap && (position - _down!).distance > slop) {
        _tap = false;
        _holdTimer?.cancel();
      }
    } else {
      _pinch();
    }
  }

  void up(int pointer) {
    final position = _pointers.remove(pointer);
    if (position == null) return;
    if (_pointers.isNotEmpty) {
      if (_pointers.length == 1) _endPinch();
      if (_pointers.length > 1) _startPinch();
      return;
    }
    final tapped = _tap;
    _cancelTouch();
    if (tapped) _onTap(position);
  }

  /// The system took the touch away, for example for its back gesture.
  void cancel(int pointer) {
    if (_pointers.remove(pointer) == null) return;
    _cancelTouch();
    if (_pointers.length == 1) _endPinch();
  }

  void resetZoom() => _setZoom(ZoomState.none);

  /// Like [resetZoom] without reporting it, for use while building.
  void forgetZoom() => _zoom = ZoomState.none;

  void dispose() {
    _holdTimer?.cancel();
    _seriesTimer?.cancel();
  }

  void _cancelTouch() {
    _tap = false;
    _holdTimer?.cancel();
    if (_holding) {
      _holding = false;
      actions.holdEnd();
    }
  }

  void _onTap(Offset position) {
    final x = position.dx / size.width;
    final forward = x < 1 / 3
        ? false
        : x > 2 / 3
        ? true
        : null;
    if (forward == null) {
      _endSeries();
      return actions.toggleControls();
    }
    if (_inSeries) {
      // The other side starts over in that direction, without a new double-tap.
      actions.tapSeek(forward: forward, first: forward != _side);
    } else if (_side == forward) {
      _inSeries = true;
      actions.undoToggle();
      actions.tapSeek(forward: forward, first: true);
    } else {
      actions.toggleControls();
    }
    _side = forward;
    _seriesTimer?.cancel();
    _seriesTimer = Timer(_inSeries ? seriesTime : doubleTapTime, _endSeries);
  }

  void _endSeries() {
    _seriesTimer?.cancel();
    _side = null;
    _inSeries = false;
  }

  (Offset, double) get _fingers {
    final [a, b, ...] = _pointers.values.toList();
    return ((a + b) / 2, max((a - b).distance, 1));
  }

  void _startPinch() {
    _endSeries();
    final (focus, distance) = _fingers;
    _startDistance = distance;
    _lastFocus = focus;
    _pinchDistance = null;
  }

  void _pinch() {
    final (focus, distance) = _fingers;
    if (_pinchDistance == null && (distance / _startDistance - 1).abs() >= pinchThreshold) {
      // Measured from here, so the picture does not jump when it starts.
      _pinchDistance = distance;
      _pinchScale = _zoom.scale;
    }
    final base = _pinchDistance;
    final scale = base == null ? _zoom.scale : (_pinchScale * distance / base).clamp(1.0, maxZoom);
    // Keeps the point between the fingers under them, then follows them.
    final center = size.center(Offset.zero);
    final offset = (_lastFocus - center) - (_lastFocus - center - _zoom.offset) * (scale / _zoom.scale);
    _setZoom(ZoomState(scale, offset + (focus - _lastFocus)));
    _lastFocus = focus;
  }

  void _endPinch() {
    if (_zoom.scale < minZoom) resetZoom();
  }

  void _setZoom(ZoomState next) {
    final limit = Offset(size.width, size.height) * ((next.scale - 1) / 2);
    final offset = next.scale <= 1
        ? Offset.zero
        : Offset(next.offset.dx.clamp(-limit.dx, limit.dx), next.offset.dy.clamp(-limit.dy, limit.dy));
    final zoom = ZoomState(next.scale, offset);
    if (zoom == _zoom) return;
    actions.zoom(_zoom = zoom);
  }
}
