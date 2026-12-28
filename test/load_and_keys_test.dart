import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/cpu_load.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/remote_keys.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/streaming.dart';

void main() {
  test(
    'CPU cap resists short spikes, drops quickly and recovers in stages',
    () {
      final load = CpuLoad();
      int busy = 0, total = 0;
      load.counters(0, 0);
      int tick(int n) {
        load.counters(busy += n, total += 100);
        return load.limit;
      }

      expect(tick(88), 60);
      expect(tick(75), 60);
      expect(tick(82), 60);
      expect(tick(85), 30);
      expect(tick(96), 15);
      expect(tick(72), 15);
      expect(List.generate(9, (_) => tick(55)), [
        15,
        15,
        30,
        30,
        30,
        45,
        45,
        45,
        60,
      ]);
      load.counters(0, 0, heat: 2);
      expect(load.limit, 30);
      load.counters(0, 0, heat: 3);
      expect(load.limit, 15);
      load.reset();
      expect(load.limit, 60);
      expect(CpuLoad.linux('cpu  50 2 10 30 4 1 1 2 90 18'), (66, 100));
    },
  );
  test('Local, host and bandwidth caps always pick the lowest rate', () {
    final m = StreamMeter()..mode = StreamMode.speed;
    expect(m.limit, 60);
    m.hostLimit = 30;
    expect(m.limit, 30);
    m.localLimit = 15;
    expect(m.limit, 15);
    m.mode = StreamMode.economy;
    expect(m.limit, 10);
    m.mode = StreamMode.quality;
    m.localLimit = 60;
    expect(m.limit, 30);
    m.hostLimit = 60;
    expect(m.limit, 45);
  });
  testWidgets('Interactive boost expires and never overrides heat or economy', (
    t,
  ) async {
    final meter = StreamMeter()
      ..mode = StreamMode.speed
      ..localLimit = 30;
    meter.input();
    expect(meter.limit, 45);
    await t.pump(const Duration(milliseconds: 1499));
    expect(meter.limit, 45);
    meter.hostLimit = 15;
    expect(meter.limit, 30);
    meter.localLimit = 15;
    meter.criticalHeat = true;
    expect(meter.limit, 15);
    meter.mode = StreamMode.economy;
    expect(meter.limit, 10);
    meter.criticalHeat = false;
    await t.pump(const Duration(milliseconds: 2));
    meter.mode = StreamMode.speed;
    expect(meter.limit, 15);
  });

  testWidgets(
    'Pointer, scroll and typing are sent now and wake one waiting frame request',
    (t) async {
      final wire = StreamController<List<int>>();
      final sent = <int>[];
      final meter = StreamMeter()
        ..mode = StreamMode.speed
        ..localLimit = 15;
      int frames = 0;
      late final Rfb rfb;
      rfb = Rfb(wire.stream, (m) => sent.add(m.first), (_, _, _) {
        if (++frames == 3) rfb.close();
      })..meter = meter;
      final run = rfb.run();
      wire.add([
        ...ascii.encode('RFB 003.008\n'),
        1,
        1,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
        1,
        ...List.filled(20, 0),
      ]);
      const update = [
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
        1,
        0,
        0,
        0,
        0,
        20,
        40,
        60,
        0,
      ];
      wire.add(update);
      await t.pump();
      expect(frames, 1);
      expect(sent.last, 3);
      sent.clear();
      rfb.pointer(0, 0, 0);
      rfb.pointer(0, 0, 8);
      rfb.pointer(0, 0, 0);
      rfb.chord(97, [0xffe3]);
      rfb.typeKeys([98, 99]);
      expect(sent, [5, 5, 5, 4, 4]);
      await t.pump();
      expect(sent, [5, 5, 5, 4, 4, 3]);
      expect(meter.limit, 30);
      wire.add(update);
      await t.pump();
      rfb.key(0xff51, true);
      rfb.key(0xff51, false);
      await t.pump(const Duration(milliseconds: 20));
      expect(sent.where((e) => e == 3), hasLength(1));
      await t.pump(const Duration(milliseconds: 15));
      expect(sent.where((e) => e == 3), hasLength(2));
      wire.add(update);
      await t.pump();
      await run;
      unawaited(wire.close());
    },
  );

  for (final apple in [false, true]) {
    for (final mac in [false, true]) {
      test('Control and Command edges, Apple client=$apple Mac host=$mac', () {
        final k = RemoteKeys(appleClient: apple, macHost: mac);
        for (final side in [0, 1]) {
          expect(k.map(0xffe3 + side), (apple == mac ? 0xffe3 : 0xffeb) + side);
          expect(k.map(0xffeb + side), (apple == mac ? 0xffeb : 0xffe3) + side);
        }
        for (final x in [0xffe1, 0xffe9, 0xff51, 99]) {
          expect(k.map(x), x);
        }
        expect(k.primary, mac ? 0xffeb : 0xffe3);
        for (final key in ['c', 'v']) {
          bool intercept(bool meta, bool ctrl, {bool shift = false}) => k
              .clipboard(key, meta: meta, ctrl: ctrl, shift: shift, alt: false);
          expect(intercept(apple, !apple), isTrue);
          expect(intercept(!apple, apple), isFalse);
          expect(intercept(apple, !apple, shift: true), isFalse);
          expect(intercept(true, true), isFalse);
        }
      });
    }
  }
  for (final kind in [DeviceKind.mac, DeviceKind.linux, DeviceKind.windows]) {
    test(
      'Direct ${kind.name} clipboard sends one ordered chord per action',
      () async {
        final api = Hermes(
          Uri.parse('https://desktop.test'),
          ' ',
          {},
          (_) async {},
        );
        addTearDown(api.close);
        final device = DirectDevice(kind, deviceAddress('desktop.test', kind));
        final s =
            Session(
                api,
                () => throw StateError('Unexpected gateway'),
                'desk',
                (_, _, _) {},
                () {},
                device: device,
              )
              ..active = true
              ..control = true;
        final wire = <List<int>>[];
        final rfb = Rfb(const Stream.empty(), wire.add, (_, _, _) {});
        s.rfb = rfb;
        addTearDown(rfb.close);
        final copied = s.transfer(null);
        rfb.onClipboard!('example');
        expect(await copied, 'example');
        await s.transfer('hello');
        final chords = wire.where((w) => w.first == 4).toList();
        expect(chords, hasLength(2));
        final key = kind == DeviceKind.mac ? 0xffeb : 0xffe3;
        for (int i = 0; i < 2; i++) {
          final bytes = ByteData.sublistView(Uint8List.fromList(chords[i]));
          final action = i == 0 ? 99 : 118;
          expect(
            [for (int j = 0; j < 4; j++) bytes.getUint32(j * 8 + 4)],
            [key, action, action, key],
          );
          expect(
            [for (int j = 0; j < 4; j++) bytes.getUint8(j * 8 + 1)],
            [1, 1, 0, 0],
          );
        }
      },
    );
  }
}
