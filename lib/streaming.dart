import 'dart:math' as math;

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
  final _watch = Stopwatch()..start();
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

  Future<void> wait(int rate) async {
    final delay = reserve(_watch.elapsedMicroseconds, rate);
    if (delay >= 500) await Future<void>.delayed(Duration(microseconds: delay));
  }
}

class StreamMeter {
  StreamMode mode = StreamMode.adaptive;
  final _watch = Stopwatch()..start();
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

  int get limit => switch (mode) {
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
