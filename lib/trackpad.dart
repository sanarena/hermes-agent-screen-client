import 'dart:async';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/foundation.dart';

enum _Mode { tap, move, drag, scroll, pinch, ignore }

/// Cursor coordinates stay in framebuffer pixels. Touch distances and camera
/// offsets are logical pixels and stay independent of display density.
class Trackpad extends ChangeNotifier {
  final void Function(int x, int y, int mask) send;
  final VoidCallback wake;
  final bool Function()? swapButtons;
  Trackpad(this.send, this.wake, {this.swapButtons});
  bool _swapping = false;
  // Pointer-only movement does not repaint the desktop.
  final camera = ValueNotifier<int>(0);
  Size screen = Size.zero, viewport = Size.zero;
  Offset pointer = Offset.zero, origin = Offset.zero;
  double zoom = 1, sensitivity = 1, scrollSpeed = 1;
  double get fit => screen.isEmpty || viewport.isEmpty
      ? 1
      : min(viewport.width / screen.width, viewport.height / screen.height);
  double get scale => fit * zoom;
  // Meet the native Mac pointer at 1x. Zoom the cursor more gently than
  // the desktop so it remains useful over small controls at high zoom.
  static const maxZoom = 6.0;
  double get cursorScale {
    if (!showPointer) return sqrt(zoom);
    // Keep the phone's fit cursor legible even on a 4K screen. Bound the
    // endpoints instead of clamping the result mid-pinch.
    final natural = .78 * sqrt(fit);
    final start = natural.clamp(.36, .78);
    final end = (natural * sqrt(maxZoom)).clamp(.65, 1.35);
    final progress = (sqrt(zoom) - 1) / (sqrt(maxZoom) - 1);
    return start + (end - start) * progress;
  }

  Offset get local => pointer * scale + origin;
  Rect get destination => origin & (screen * scale);
  int buttons = 0;
  // Screen Sharing can start with the Mac pointer away from our local
  // cursor. Move on finger-down, before a potential button edge on lift.
  bool positionOnTouch = false;
  // With the cursor in the video, waiting another vsync before sending a
  // move adds directly to visible latency. Flush the leading motion now and
  // coalesce subsequent positions until the display catches up.
  bool eagerMotion = false;
  // A physical mouse on a viewer without native custom cursor support.
  bool paintMouse = false;
  bool _sentAhead = false;
  void _leadMotion() {
    if (!eagerMotion || !_queued || _sentAhead) return;
    if (pointer.dx.round() == _lastX && pointer.dy.round() == _lastY) return;
    _sentAhead = true;
    _emit(buttons);
  }

  bool enabled = false, showPointer = false, dragLock = false;
  bool _queued = false;
  int _lastX = -1, _lastY = -1;
  final _fingers = <int, Offset>{};
  final _moved = <int>{};
  bool get dragging => _mode == _Mode.drag && buttons != 0;
  bool get touching => _fingers.isNotEmpty && showPointer;
  _Mode _mode = _Mode.tap;
  Timer? _hold;
  int _peak = 0;
  Offset _anchor = Offset.zero,
      _previous = Offset.zero,
      _residual = Offset.zero,
      _inertia = Offset.zero;
  double _span = 0, _initialZoom = 1;
  Duration _begin = Duration.zero, _lastTime = Duration.zero;
  Duration? _lastTap;
  bool _secondTap = false, _tapValid = true;

  void layout(Size remote, Size area) {
    if (screen == remote && viewport == area) return;
    if (screen != remote) {
      // Keep the click target fixed if WebRTC changes encoding resolution.
      pointer = screen.width <= 1 || screen.height <= 1
          ? remote.center(Offset.zero)
          : Offset(
              pointer.dx * (remote.width - 1) / (screen.width - 1),
              pointer.dy * (remote.height - 1) / (screen.height - 1),
            );
      screen = remote;
      _lastX = _lastY = -1;
    }
    viewport = area;
    origin = _target();
  }

  Offset _target() {
    double axis(double area, double image, double at) {
      if (image <= area) return (area - image) / 2;
      return (area / 2 - at).clamp(area - image, 0);
    }

    return Offset(
      axis(viewport.width, screen.width * scale, pointer.dx * scale),
      axis(viewport.height, screen.height * scale, pointer.dy * scale),
    );
  }

  void setZoom(double value) {
    zoom = value.clamp(1, maxZoom);
    origin = _target();
    camera.value++;
    notifyListeners();
  }

  void _emit(int mask) {
    if (!enabled || screen.isEmpty) return;
    _lastX = pointer.dx.round();
    _lastY = pointer.dy.round();
    _queued = false;
    // The common pointer mask uses 1 for left, 2 for middle and 4 for
    // right. Keep local gesture state and all wheel bits untouched.
    if (_swapping) {
      mask = (mask & ~5) | ((mask & 1) << 2) | ((mask & 4) >> 2);
    }
    send(_lastX, _lastY, mask);
  }

  void _button(int mask) {
    // Changing the preference during a drag takes effect on the next press.
    if (buttons & 5 == 0 && mask & 5 != 0) {
      _swapping = swapButtons?.call() ?? false;
    }
    buttons = mask;
    _emit(mask);
  }

  void _move(Offset point) {
    if (screen.isEmpty) return;
    pointer = Offset(
      point.dx.clamp(0, screen.width - 1),
      point.dy.clamp(0, screen.height - 1),
    );
    _queued = enabled;
    wake();
  }

  void mouse(Offset localPosition, int mask) {
    // Use the physical mouse position directly at fit. In zoom mode the
    // on-screen pointer follows the same full-screen reference as at fit.
    if (!enabled || screen.isEmpty) return;
    showPointer = false;
    final start =
        (viewport.center(Offset.zero) - screen.center(Offset.zero) * fit);
    final coordinate = (localPosition - start) / fit;
    if (zoom == 1 && buttons == 0 && !destination.contains(localPosition)) {
      return;
    }
    _move(coordinate);
    if (mask != buttons) {
      _button(mask);
    } else {
      _leadMotion();
    }
  }

  void wheel(Offset pixels, {double unit = 32}) {
    if (!enabled || screen.isEmpty) return;
    unit /= scrollSpeed;
    double steps(double current, double amount, int negative, int positive) {
      if (current * amount < 0) current = 0;
      final total = current + amount;
      final n = (total / unit).truncate().clamp(-8, 8);
      for (int i = 0; i < n.abs(); i++) {
        _emit(buttons | (n < 0 ? negative : positive));
        _emit(buttons);
      }
      return total.remainder(unit);
    }

    _residual = Offset(
      steps(_residual.dx, pixels.dx, 32, 64),
      steps(_residual.dy, pixels.dy, 8, 16),
    );
  }

  void down(int id, Offset p, Duration time) {
    if (screen.isEmpty) return;
    _inertia = Offset.zero;
    _residual = Offset.zero;
    _hold?.cancel();
    _fingers[id] = p;
    if (_fingers.length == 1) {
      if (positionOnTouch &&
          enabled &&
          (_lastX != pointer.dx.round() || _lastY != pointer.dy.round())) {
        _emit(0);
      }
      _tapValid = true;
      _mode = _Mode.tap;
      _peak = 1;
      _anchor = _previous = p;
      _begin = _lastTime = time;
      _secondTap = _lastTap != null && (time - _lastTap!).inMilliseconds < 300;
      _lastTap = null;
      showPointer = true;
      notifyListeners();
      _hold = Timer(const Duration(milliseconds: 380), () {
        if (enabled && _mode == _Mode.tap && _fingers.length == 1) {
          _mode = _Mode.drag;
          _button(1);
          notifyListeners();
        }
      });
    } else if (_fingers.length == 2 && _mode == _Mode.tap && _peak == 1) {
      _moved.clear();
      _peak = 2;
      _anchor = _previous = _center;
      _span = _distance;
      _initialZoom = zoom;
      _lastTime = time;
    } else {
      _mode = _Mode.ignore;
      if (buttons != 0) _button(0);
    }
  }

  Offset get _center => (_fingers.values.first + _fingers.values.last) / 2;
  double get _distance =>
      (_fingers.values.first - _fingers.values.last).distance;
  void move(int id, Offset p, Duration time) {
    if (!_fingers.containsKey(id) || _mode == _Mode.ignore) return;
    _fingers[id] = p;
    if (_fingers.length != _peak) return;
    final dt = ((time - _lastTime).inMicroseconds / 1e6).clamp(.004, .08);
    if (_peak == 1) {
      if (_mode == _Mode.tap) {
        if ((p - _anchor).distance < 3.5) return;
        _hold?.cancel();
        _mode = (dragLock || _secondTap) && enabled ? _Mode.drag : _Mode.move;
        if (_mode == _Mode.drag) _button(1);
      }
      final delta = p - _previous;
      final speed = delta.distance / dt;
      final gain = .57 + 1.16 * (speed / (speed + 480));
      _move(pointer + delta * (sensitivity * gain / scale));
      _leadMotion();
      _previous = p;
    } else if (_peak == 2) {
      if ((_center - _anchor).distance > 5 || (_distance - _span).abs() > 8) {
        _tapValid = false;
      }
      _moved.add(id);
      // iOS reports contacts individually. Wait for the partner before
      // classifying a parallel swipe as a spread.
      if (_mode == _Mode.tap &&
          _moved.length < 2 &&
          (time - _lastTime).inMilliseconds < 55) {
        return;
      }
      final center = _center;
      final drift = (center - _anchor).distance;
      final separation = (_distance - _span).abs();
      if (_mode == _Mode.tap) {
        if (separation > max(8, _span * .045) && separation > drift * 1.25) {
          _mode = _Mode.pinch;
        } else if (drift > 5 && drift > separation * .65) {
          _mode = _Mode.scroll;
        } else {
          return;
        }
      }
      if (_mode == _Mode.pinch) {
        setZoom(_initialZoom * _distance / max(1, _span));
      } else if (_mode == _Mode.scroll) {
        var delta = _previous - center;
        final travel = center - _anchor;
        if (travel.dx.abs() > travel.dy.abs() * 2.2) {
          delta = Offset(delta.dx, 0);
        }
        if (travel.dy.abs() > travel.dx.abs() * 2.2) {
          delta = Offset(0, delta.dy);
        }
        wheel(delta, unit: 19);
        _inertia = Offset.lerp(_inertia, delta / dt, .33)!;
      }
      _previous = center;
    }
    _lastTime = time;
  }

  void up(int id, Duration time) {
    if (_fingers.remove(id) == null) return;
    _hold?.cancel();
    if (_fingers.isNotEmpty) {
      // Measure fling speed when scrolling ends, before the second lift.
      if (_mode == _Mode.scroll && (time - _lastTime).inMilliseconds >= 75) {
        _inertia = Offset.zero;
      }
      return;
    }
    if (_tapValid &&
        _mode == _Mode.tap &&
        (time - _begin).inMilliseconds < 360) {
      _button(_peak == 2 ? 4 : 1);
      _button(0);
      if (_peak == 1) _lastTap = time;
    } else if (_mode == _Mode.drag) {
      // A quick lift may precede the next display tick. Send the final
      // position with the button still down before dropping the item.
      if (_queued &&
          (pointer.dx.round() != _lastX || pointer.dy.round() != _lastY)) {
        _emit(buttons);
      }
      _button(0);
    } else if (_mode == _Mode.scroll &&
        (time - _lastTime).inMilliseconds < 155 &&
        _inertia.distance > 160) {
      if (_inertia.distance > 1500) {
        _inertia = _inertia * (1500 / _inertia.distance);
      }
      wake();
    } else {
      _inertia = Offset.zero;
    }
    _mode = _Mode.ignore;
    notifyListeners();
  }

  /// Flush the latest queued motion at display cadence. Click edges always flush
  /// immediately. Camera easing depends on elapsed time, not device refresh rate.
  bool tick(double dt) {
    _sentAhead = false;
    if (_queued) {
      if (pointer.dx.round() != _lastX || pointer.dy.round() != _lastY) {
        _emit(buttons);
        _sentAhead = eagerMotion;
      }
      _queued = false;
    }
    final previous = origin;
    final target = _target();
    final travel = target - origin;
    final following = travel.distance > .25;
    if (following) {
      origin += travel * (1 - exp(-18 * dt));
      final p = pointer * scale;
      double visible(double o, double cursor, double edge, double length) {
        if (length <= edge) return (edge - length) / 2;
        return o.clamp(-cursor, edge - cursor).clamp(edge - length, 0);
      }

      origin = Offset(
        visible(origin.dx, p.dx, viewport.width, screen.width * scale),
        visible(origin.dy, p.dy, viewport.height, screen.height * scale),
      );
    } else {
      origin = target;
    }
    if (origin != previous) camera.value++;
    final glide = _fingers.isEmpty && _inertia.distance > 35;
    if (glide) {
      wheel(_inertia * dt, unit: 19);
      _inertia *= exp(-7.8 * dt);
    }
    if (following || showPointer || paintMouse || zoom > 1) notifyListeners();
    return following || glide || _sentAhead;
  }

  void cancel() {
    _hold?.cancel();
    _fingers.clear();
    _sentAhead = false;
    _queued = false;
    _mode = _Mode.ignore;
    _inertia = _residual = Offset.zero;
    _lastTap = null;
    if (buttons != 0) _button(0);
    _lastX = _lastY = -1;
  }

  @override
  void dispose() {
    cancel();
    camera.dispose();
    super.dispose();
  }
}
