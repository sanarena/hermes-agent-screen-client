import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/streaming.dart';

Future<void> main(List<String> args) async {
  final fixture = base64Encode(
    File('tool/cursor_fixture.py').readAsBytesSync(),
  );
  final p = await Process.start('ssh', [
    args.first,
    "/usr/bin/python3 -c \"import base64;exec(base64.b64decode('$fixture'))\"",
  ]);
  p.stderr.listen(stderr.add);
  final ready = Completer<void>();
  final stream = Rfb(p.stdout, p.stdin.add, (_, _, _) {
    if (!ready.isCompleted) ready.complete();
  });
  final meter = StreamMeter();
  stream.meter = meter;
  final updates = <CursorShape>[];
  stream.onCursor = (c) {
    if (c == null) return;
    updates.add(c);
    stdout.writeln(
      'shape ${c.width}x${c.height} at ${c.hotX},${c.hotY} rgba ${c.rgba.take(4).toList()}',
    );
  };
  bool closing = false;
  Object? failure;
  final done = stream.run().catchError((Object error) {
    if (!ready.isCompleted) {
      ready.completeError(error);
    } else if (!closing) {
      failure = error;
    }
  });
  try {
    await ready.future.timeout(const Duration(seconds: 60));
    stream.localPointer(true);
    for (final mode in [StreamMode.quality, StreamMode.economy]) {
      meter.mode = mode;
      final shapes = <CursorShape>[];
      for (final x in [50, 150, 250, 350, 450, 550]) {
        final before = updates.length;
        stream.pointer(x, 75, 0);
        await Future.delayed(const Duration(milliseconds: 450));
        for (int i = 0; i < 30 && before == updates.length; i++) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
        if (failure != null) throw failure!;
        if (updates.length == before) throw StateError('No shape at x=$x');
        final shape = updates.last;
        if (shapes.any(shape.sameAs)) {
          throw StateError('Duplicate shape at x=$x');
        }
        shapes.add(shape);
      }
      final custom = shapes[4];
      if (custom.hotX != 5 ||
          custom.hotY != 7 ||
          custom.width != 19 ||
          custom.height != 23 ||
          custom.rgba[3] != 128) {
        throw StateError('Custom cursor mismatch');
      }
      if (shapes.last.rgba.any((v) => v != 0)) {
        throw StateError('Cursor should be hidden');
      }
      stdout.writeln('${mode.label} passed');
    }
  } finally {
    closing = true;
    stream.close();
    await p.stdin.close();
    await done.timeout(const Duration(seconds: 10));
    if (await p.exitCode != 0) throw StateError('Remote fixture failed');
  }
}
