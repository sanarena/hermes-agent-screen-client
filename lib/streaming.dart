import 'dart:math' as math;

enum StreamMode {
  adaptive('Automatic'),
  quality('Maximum quality'),
  speed('Maximum speed'),
  economy('Low bandwidth');

  final String label;
  const StreamMode(this.label);
}

class StreamMeter {
  StreamMode mode = StreamMode.adaptive;
  final _watch = Stopwatch()..start();
  int _last = 0, _bytes = 0, _frames = 0;
  int fps = 0, kbps = 0, load = 0, latency = 0;
  void received(int size) {
    _bytes += size;
  }

  void frame() => _frames++;
  void sample() {
    final elapsed = _watch.elapsedMilliseconds - _last;
    if (elapsed < 900) return;
    _last += elapsed;
    fps = (_frames * 1000 / elapsed).round();
    kbps = (_bytes * 8 / elapsed).round();
    _bytes = _frames = 0;
    final pressured = latency > 165 || kbps > 14000;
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
  int delay(int elapsedMicros) => math.max(0, 1000000 ~/ limit - elapsedMicros);
}
