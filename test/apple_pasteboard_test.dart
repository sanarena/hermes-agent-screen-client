import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/apple_pasteboard.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';
import 'package:hermes_screens/rfb.dart';

Uint8List word(int n) => (ByteData(4)..setUint32(0, n)).buffer.asUint8List();
List<int> field(String s) => [
  ...word(utf8.encode(s).length),
  ...utf8.encode(s),
];
List<int> flavor(String type, String value) => [
  ...field(type),
  ...word(0),
  ...word(1),
  ...field('type'),
  ...field('test'),
  ...field(value),
];

List<int> reply(int id, List<int> bytes) {
  final z = zlib.encode(bytes);
  return [
    31,
    0,
    0,
    0,
    ...word(id),
    ...word(bytes.length),
    ...word(z.length),
    ...z,
  ];
}

const changed = [20, 0, 0, 4, 0, 1, 0, 2];
const heartbeat = [20, 0, 0, 4, 0, 1, 0, 4];
const caps = [
  0,
  0,
  0,
  0,
  0,
  18,
  0xbf,
  0xf6,
  0xe7,
  0x2f,
  0xec,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
  0,
];

class Fixture {
  final wire = StreamController<List<int>>();
  final writes = <List<int>>[];
  late final rfb = Rfb(wire.stream, writes.add, (_, _, _) {});
  late final running = rfb.run(password: 'sample');
  Iterable<List<int>> get fetches => writes.where((m) => m.first == 11);
  void start({List<int> name = caps, String version = '889'}) {
    unawaited(running);
    wire.add([
      ...ascii.encode('RFB 003.$version\n'),
      1,
      2,
      ...List.filled(16, 0),
      ...word(0),
      0,
      1,
      0,
      1,
      ...List.filled(16, 0),
      ...word(name.length),
      ...name,
    ]);
  }

  Future<void> stop() async {
    final ended = expectLater(
      running,
      throwsA(
        isA<Problem>().having(
          (e) => e.message,
          'reason',
          'Screen stream ended.',
        ),
      ),
    );
    await wire.close();
    await ended;
  }
}

void main() {
  testWidgets('Passive Apple pasteboard pulls on change without a key event', (
    t,
  ) async {
    final f = Fixture()..start();
    await t.pump();
    f.rfb.localPointer(true);
    final writes = f.writes.length;
    String? received;
    f.rfb.watchClipboard((_) async {
      received = await f.rfb.copyAppleText(null);
    });
    f.wire.add([...heartbeat, ...changed]);
    await t.pump();
    expect(f.fetches.single.last, 1);
    f.wire.add(
      reply(1, [...word(1), ...flavor('public.utf8-plain-text', 'new 🎧')]),
    );
    await t.pump();
    expect(received, 'new 🎧');
    f.rfb.watchClipboard(null);
    f.wire.add(changed);
    await t.pump();
    expect(f.fetches, hasLength(1));
    expect(f.writes.skip(writes).where((m) => m.first == 4), isEmpty);
    await f.stop();
  });

  testWidgets(
    'Only pull on Copy, match IDs, resume frames and fetch unchanged text',
    (t) async {
      final f = Fixture()..start(name: ascii.encode('Mac'));
      await t.pump();
      expect(f.writes.first, ascii.encode('RFB 003.008\n'));
      expect(f.writes[3], [1]);
      expect(f.writes[4].length, 66);
      expect(f.rfb.appleClipboard, isTrue);
      f.rfb.localPointer(true);
      f.wire.add([...heartbeat, ...changed]);
      await t.pump();
      expect(f.fetches, isEmpty);
      f.rfb.pointer(0, 0, 4);
      expect(f.writes.last, [5, 4, 0, 0, 0, 0]);
      final result = f.rfb.copyAppleText(0xffeb);
      expect(f.writes.last.take(8), [4, 1, 0, 0, 0, 0, 255, 235]);
      f.wire.add(heartbeat);
      await t.pump(const Duration(milliseconds: 35));
      expect(f.fetches, isEmpty);
      f.wire.add([...changed, ...changed, 0, 0, 0, 0]);
      await t.pump();
      expect(f.fetches.single, [11, 0, 0, 0, 0, 0, 0, 1]);
      expect(f.writes.last.first, 11);
      const sample = 'Café 🎧\n東京';
      final data = [
        ...word(1),
        ...flavor('public.html', '<p>First</p>'),
        ...word(2),
        ...flavor('public.rtf', 'rich'),
        ...flavor('public.utf8-plain-text', sample),
      ];
      for (final b in [
        ...reply(99, [...word(0)]),
        ...reply(1, data),
      ]) {
        f.wire.add([b]);
      }
      await t.pump();
      expect(await result, sample);
      expect(f.writes.last.first, 3);
      final second = f.rfb.copyAppleText(0xffeb);
      await t.pump(const Duration(milliseconds: 300));
      expect(f.fetches.last.last, 2);
      f.wire.add(reply(2, data));
      await t.pump();
      expect(await second, sample);
      await f.stop();
    },
  );

  testWidgets(
    'Returning to Watch cancels a pending copy and ignores late data',
    (t) async {
      final f = Fixture()..start();
      await t.pump();
      f.rfb.localPointer(true);
      final pending = expectLater(
        f.rfb.copyAppleText(0xffeb),
        throwsA(isA<Problem>()),
      );
      f.wire.add(changed);
      await t.pump();
      f.rfb.localPointer(false);
      f.wire.add([
        ...reply(1, [...word(1), ...flavor('public.utf8-plain-text', 'old')]),
        ...changed,
      ]);
      await t.pump(const Duration(seconds: 1));
      await pending;
      expect(f.fetches.length, 1);
      expect(() => f.rfb.sendClipboard('ignored'), throwsA(isA<Problem>()));
      await f.stop();
    },
  );

  testWidgets(
    'Classic VNC and Apple servers without pasteboard support keep CutText',
    (t) async {
      for (final version in ['008', '889']) {
        final f = Fixture()
          ..start(
            version: version,
            name: version == '889'
                ? ([...caps]..[9] = 0)
                : ascii.encode('Desktop'),
          );
        await t.pump();
        expect(f.rfb.appleClipboard, isFalse);
        f.rfb.localPointer(true);
        f.rfb.sendClipboard('é');
        expect(f.writes.last, [6, 0, 0, 0, 0, 0, 0, 1, 233]);
        String? text;
        f.rfb.onClipboard = (s) => text = s;
        f.wire.add([3, 0, 0, 0, 0, 0, 0, 1, 233]);
        await t.pump();
        expect(text, 'é');
        await f.stop();
      }
    },
  );

  test('Apple paste is UTF-8 with a sync flush and bounded expansion', () {
    const sample = 'Über 👋';
    final packet = ApplePasteboard.publish(sample);
    expect(packet.first, 31);
    expect(packet.sublist(packet.length - 4), [0, 0, 255, 255]);
    final body = Uint8List.sublistView(packet, 16);
    final size = ByteData.sublistView(packet).getUint32(8);
    expect(ApplePasteboard.read(body, size), sample);
    expect(() => ApplePasteboard.read(body, size - 1), throwsFormatException);
    expect(
      () => ApplePasteboard.read(body, ApplePasteboard.maxArchive + 1),
      throwsA(isA<Problem>()),
    );
    expect(
      () => ApplePasteboard.publish('é' * 600000),
      throwsA(isA<Problem>()),
    );
    expect(
      ApplePasteboard.supported(Uint8List.fromList([...caps]..[5] = 17)),
      isFalse,
    );
  });
  test('Copy and Paste across a Mac VNC session on loopback', () async {
    const sample = 'Clipboard 🖥️\nLínea dos';
    final host = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(host.close);
    final device = DirectDevice(
      DeviceKind.mac,
      Uri(scheme: 'vnc', host: host.address.address, port: host.port),
      password: 'sample',
    );
    final api = Hermes(device.address, '', {}, (_) async {});
    addTearDown(api.close);
    final session = Session(
      api,
      () => throw StateError('Unexpected gateway'),
      '',
      (_, _, _) {},
      () {},
      device: device,
    );
    addTearDown(session.close);
    final accepted = host.first;
    final connecting = session.connect();
    final socket = await accepted;
    addTearDown(socket.destroy);
    final bytes = StreamIterator(socket.expand((b) => b));
    Future<Uint8List> read(int length) async {
      final result = Uint8List(length);
      for (int i = 0; i < length; i++) {
        if (!await bytes.moveNext()) fail('Unexpected end of VNC stream');
        result[i] = bytes.current;
      }
      return result;
    }

    socket.add(ascii.encode('RFB 003.889\n'));
    expect(await read(12), ascii.encode('RFB 003.008\n'));
    socket.add([1, 2, ...List.filled(16, 1)]);
    expect((await read(1)).single, 2);
    await read(16);
    socket.add(word(0));
    expect((await read(1)).single, 1);
    socket.add([0, 1, 0, 1, ...List.filled(16, 0), ...field('Screen Sharing')]);
    expect((await read(66)).first, 33);
    expect((await read(20)).first, 0);
    expect((await read(20)).first, 2);
    expect((await read(10)).first, 3);
    socket.add([0, 0, 0, 1, ...word(0), 0, 1, 0, 1, ...word(0), ...word(0)]);
    await connecting;
    expect(session.canSend, isTrue);
    // The frame pacer can issue the next incremental request before or after
    // Session takes control and changes encodings.
    final setup = await read(50);
    final modeAt = setup.first == 3 ? 10 : 0;
    expect(setup.sublist(modeAt, modeAt + 12), [
      10,
      0,
      0,
      1,
      21,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
    ]);
    expect(setup[modeAt + 12], 2);
    expect(setup[modeAt == 0 ? 40 : 0], 3);
    final copying = session.transfer(null);
    final keys = await read(32);
    expect(keys.sublist(4, 8), word(0xffeb));
    expect(keys.sublist(12, 16), word(99));
    socket.add(changed);
    final fetch = await read(8);
    expect(fetch.first, 11);
    socket.add(
      reply(ByteData.sublistView(fetch).getUint32(4), [
        ...word(1),
        ...flavor('public.utf8-plain-text', sample),
      ]),
    );
    expect(await copying, sample);

    final pasting = session.transfer(sample);
    final header = ByteData.sublistView(await read(16));
    expect(header.getUint8(0), 31);
    final sent = zlib.decode(await read(header.getUint32(12)));
    expect(header.getUint32(8), sent.length);
    expect(sent, [
      ...word(1),
      ...field('public.utf8-plain-text'),
      ...word(0),
      ...word(0),
      ...field(sample),
    ]);
    await pasting;
    final pasteKeys = await read(32);
    expect(pasteKeys.sublist(4, 8), word(0xffeb));
    expect(pasteKeys.sublist(12, 16), word(118));
    await session.setControl(false);
    await expectLater(session.transfer(null), throwsA(isA<Problem>()));
    await session.close();
  }, timeout: const Timeout(Duration(seconds: 10)));
}
