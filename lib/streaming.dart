import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';

enum StreamMode {
  adaptive('Automatic · up to 60 fps'),
  quality('Full color · 45 fps'),
  speed('Full color · 60 fps'),
  economy('Low bandwidth · 10 fps');

  final String label;
  const StreamMode(this.label);

  static StreamMode saved(int? index) =>
      index == null || index < 0 || index >= values.length
      ? speed
      : values[index];
}

/// Keep a steady cadence even when timer wakeups arrive a little late.
/// A stalled stream starts fresh instead of trying to catch up with a burst.
class FramePacer {
  final _watch = clock.stopwatch()..start();
  int? _next;
  int _rate = 0;

  int reserve(int now, int rate) {
    final period = Duration.microsecondsPerSecond ~/ rate;
    final target = _next;
    final start = target == null || rate != _rate || now - target >= period
        ? now
        : target;
    _rate = rate;
    _next = start + period;
    return math.max(0, start - now);
  }

  void reset() => _next = null;

  Timer? _timer;
  Completer<void>? _pending;

  void wake() {
    final pending = _pending;
    if (pending == null) return;
    _timer?.cancel();
    _timer = null;
    _pending = null;
    pending.complete();
  }

  // The first input after an idle period can bring forward one pull.
  // Subsequent events share the new deadline instead of causing a burst.
  void accelerate(int rate) {
    if (_pending == null || rate <= _rate) return;
    reserve(_watch.elapsedMicroseconds, rate);
    wake();
  }

  Future<void> wait(int rate) async {
    final delay = reserve(_watch.elapsedMicroseconds, rate);
    if (delay < 500) return;
    final pending = _pending = Completer<void>();
    _timer = Timer(Duration(microseconds: delay), wake);
    await pending.future;
  }
}

class StreamMeter {
  StreamMode mode = StreamMode.adaptive;
  final _watch = clock.stopwatch()..start();
  int _last = 0, _bytes = 0, _frames = 0, _paints = 0;
  int fps = 0, paintedFps = 0, kbps = 0, load = 0, latency = 0;
  void received(int size) {
    _bytes += size;
  }

  void frame() => _frames++;
  void painted() => _paints++;
  void sample() {
    final elapsed = _watch.elapsedMilliseconds - _last;
    if (elapsed < 900) return;
    _last += elapsed;
    fps = (_frames * 1000 / elapsed).round();
    paintedFps = (_paints * 1000 / elapsed).round();
    kbps = (_bytes * 8 / elapsed).round();
    _bytes = _frames = _paints = 0;
    // A fast LAN can carry a full-rate stream well above 14 Mbps.
    final pressured = latency > 165 || (kbps > 14000 && fps < limit * 0.6);
    load = (load + (pressured ? 2 : -1)).clamp(0, 6);
  }

  int localLimit = 60, hostLimit = 60;
  bool criticalHeat = false;
  int _activeUntil = 0;
  bool get interacting => _watch.elapsedMilliseconds < _activeUntil;
  void input() => _activeUntil = _watch.elapsedMilliseconds + 1500;

  int get cpuLimit {
    final cap = math.min(localLimit, hostLimit);
    if (criticalHeat || cap == 60 || !interacting) return cap;
    // Keep motion fluid without returning to full load on a busy machine.
    return cap == 15 ? 30 : 45;
  }

  int get limit => math.min(cpuLimit, requested);
  int get requested => switch (mode) {
    StreamMode.speed => 60,
    StreamMode.quality => 45,
    StreamMode.economy => 10,
    StreamMode.adaptive =>
      load >= 4
          ? 15
          : load >= 2
          ? 28
          : 60,
  };
  bool get reduced =>
      mode == StreamMode.economy || (mode == StreamMode.adaptive && load >= 4);
}
