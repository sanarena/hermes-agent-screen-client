import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/streaming.dart';

void main() {
  test('60 fps is the default and saved limits are preserved', () {
    final meter = StreamMeter()..mode = StreamMode.saved(null);
    meter.load = 6;
    expect(meter.limit, 60);
    expect(meter.reduced, isFalse);
    for (final mode in StreamMode.values) {
      expect(StreamMode.saved(mode.index), mode);
    }
    meter.mode = StreamMode.saved(3);
    expect(meter.limit, 10);
    meter.mode = StreamMode.saved(1);
    expect(meter.limit, 45);
  });

  test('Timer jitter does not accumulate or cause a burst after a stall', () {
    final pacer = FramePacer();
    int now = 0;
    for (int i = 0; i < 600; i++) {
      now += pacer.reserve(now, 60);
      expect(now, i * 16666);
      // Timer jitter plus the cost of sending and receiving the frame.
      now += 8000 + i % 5 * 1200;
    }
    now += 1000000;
    expect(pacer.reserve(now, 60), 0);
    expect(pacer.reserve(now + 1000, 60), 15666);
    expect(pacer.reserve(now + 2000, 10), 0);
    expect(pacer.reserve(now + 3000, 10), 99000);
  });

  testWidgets(
    'Only one phone request ahead, hidden sessions drain then pause',
    (t) async {
      final wire = StreamController<List<int>>();
      final requests = <List<int>>[];
      final frames = <int>[];
      late final Rfb remote;
      remote =
          Rfb(
              wire.stream,
              (msg) {
                if (msg.first == 3) requests.add(msg);
              },
              (_, w, h) {
                frames.add(w);
                if (frames.length == 3) remote.close();
              },
            )
            ..phoneBroadcast = true
            ..meter = (StreamMeter()..mode = StreamMode.speed);
      final run = remote.run();
      wire.add([
        ...ascii.encode('RFB 003.008\n'),
        1,
        1,
        0,
        0,
        0,
        0,
        0,
        8,
        0,
        4,
        ...List.filled(20, 0),
      ]);
      await t.pump();
      expect(requests, hasLength(1));
      const header = [0, 0, 0, 1, 0, 0, 0, 0, 0, 8, 0, 4, 0, 0, 0, 7, 0x90, 3];
      wire.add(header);
      await t.pump();
      expect(requests, hasLength(2));
      expect(frames, isEmpty);
      remote.visible = false;
      wire.add([1, 2, 3, ...header, 4, 5, 6]);
      await t.pump();
      expect(frames, [8, 8]);
      expect(requests, hasLength(2));
      remote.visible = true;
      remote.visible = true;
      expect(requests, hasLength(3));
      wire.add([...header, 7, 8, 9]);
      await t.pump();
      expect(frames, [8, 8, 8]);
      expect(requests, hasLength(4));
      unawaited(wire.close());
      await t.pump();
      await run;
    },
  );
}
