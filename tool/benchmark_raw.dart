// Run with dart compile exe tool/benchmark_raw.dart -o build/bench && build/bench
// Times synthetic raw rectangle updates through the RFB parser. Excludes
// transport and UI rendering. Discard the first five updates for warm-up.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hermes_screens/rfb.dart';

Future<void> main() async {
  const w = 3024, h = 1964;
  for (final small in [false, true]) {
    final width = small ? 700 : w, height = small ? 240 : h;
    final init = Uint8List.fromList([
      ...ascii.encode('RFB 003.008\n'),
      1,
      1,
      0,
      0,
      0,
      0,
      w >> 8,
      w & 255,
      h >> 8,
      h & 255,
      ...List.filled(20, 0),
    ]);
    final header = Uint8List.fromList([
      0,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
      width >> 8,
      width & 255,
      height >> 8,
      height & 255,
      0,
      0,
      0,
      0,
    ]);
    final pixels = Uint8List(width * height * 4)
      ..fillRange(0, width * height * 4, 85);
    final count = small ? 700 : 38;
    final frames = <int>[];
    final times = Stopwatch()..start();
    late Rfb remote;
    remote = Rfb(
      Stream.fromIterable([
        init,
        for (int i = 0; i < count; i++) ...[header, pixels],
      ]),
      (_) {},
      (bytes, _, _) {
        if (bytes[3] != 255 ||
            bytes[(height - 1) * w * 4 + width * 4 - 1] != 255 ||
            bytes[0] != 85) {
          throw StateError('Unexpected pixel data');
        }
        frames.add(times.elapsedMicroseconds);
        times.reset();
        if (frames.length == count) remote.close();
      },
    );
    await remote.run();
    if (frames.length != count) throw StateError("Incomplete run");
    final values = frames.skip(5).toList()..sort();
    stdout.writeln(
      'raw ${width}x$height median ${values[values.length ~/ 2]}us  p90 ${values[values.length * 9 ~/ 10]}us',
    );
  }
}
