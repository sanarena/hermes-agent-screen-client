import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/frame.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/phone_share.dart';
import 'package:hermes_screens/remote_keyboard.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/trackpad.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'Raw updates preserve color, odd edges, stride and surrounding pixels',
    () async {
      const w = 39, h = 13;
      final wire = <int>[
        ...ascii.encode('RFB 003.008\n'),
        1,
        1,
        0,
        0,
        0,
        0,
        0,
        w,
        0,
        h,
        ...List.filled(20, 0),
      ];
      final expected = Uint32List(w * h)..fillRange(0, w * h, 0xff000000);
      int count = 0;
      for (final width in [
        1,
        2,
        3,
        7,
        8,
        9,
        15,
        16,
        17,
        29,
        30,
        31,
        32,
        33,
        34,
        35,
      ]) {
        final x = 1 + count % 3, y = 1 + count % 7;
        wire.addAll([0, 0, 0, 1, 0, x, 0, y, 0, width, 0, 4, 0, 0, 0, 0]);
        for (int row = 0; row < 4; row++) {
          for (int col = 0; col < width; col++) {
            final r = (col * 13 + row) % 256,
                g = 255 - count,
                b = (col + count) % 256;
            wire.addAll([r, g, b, col * 7]);
            expected[(y + row) * w + x + col] =
                0xff000000 | r | (g << 8) | (b << 16);
          }
        }
        count++;
      }
      for (final chunk in [wire.length, 11, 1001]) {
        int frames = 0;
        final data = Uint8List.fromList(wire);
        late Rfb remote;
        remote = Rfb(
          Stream.fromIterable([
            for (int i = 0; i < wire.length; i += chunk)
              Uint8List.sublistView(data, i, (i + chunk).clamp(0, wire.length)),
          ]),
          (_) {},
          (_, width, height) {
            if (++frames == count) remote.close();
          },
        );
        await remote.run();
        expect(frames, count);
        expect(remote.pixels, expected);
      }
    },
  );

  test('Sparse tile cache rebases without losing a previous update', () async {
    final remote = Rfb(const Stream.empty(), (_) {}, (_, _, _) {})
      ..width = 1024
      ..height = 1024
      ..pixels = Uint32List(1024 * 1024);
    var frame = await DesktopFrame.next(remote, null);
    for (int i = 0; i < 7; i++) {
      final x = i % 4 * DesktopStream.tile, y = i ~/ 4 * DesktopStream.tile;
      remote.pixels[y * 1024 + x] = 0xff00ff00;
      remote.mark(x, y, 1, 1);
      final next = await DesktopFrame.next(remote, frame);
      frame.dispose();
      frame = next;
      expect(frame.overlay.length, lessThanOrEqualTo(6));
    }
    expect(frame.overlay, isEmpty);
    final bytes = await frame.base.toByteData();
    for (int i = 0; i < 7; i++) {
      final at = ((i ~/ 4 * 1024 + i % 4) * DesktopStream.tile) * 4;
      expect(bytes!.getUint32(at, Endian.little), 0xff00ff00);
    }
    frame.dispose();
    remote.close();
  });

  test('Mac touch positions on first contact with one click per tap and no input in Watch', () {
    final events = <(int, int, int)>[];
    final pad = Trackpad((x, y, mask) => events.add((x, y, mask)), () {})
      ..positionOnTouch = true;
    addTearDown(pad.dispose);
    pad.layout(const Size(3024, 1964), const Size(428, 750));
    pad.down(1, Offset.zero, Duration.zero);
    pad.up(1, const Duration(milliseconds: 40));
    expect(events, isEmpty);
    pad.enabled = true;
    pad.down(2, Offset.zero, const Duration(milliseconds: 100));
    expect(events, [(1512, 982, 0)]);
    pad.up(2, const Duration(milliseconds: 150));
    pad.down(3, Offset.zero, const Duration(milliseconds: 500));
    pad.up(3, const Duration(milliseconds: 540));
    expect(events.map((e) => e.$3), [0, 1, 0, 1, 0]);
    pad.cancel();
    pad.down(4, Offset.zero, const Duration(seconds: 1));
    pad.down(5, const Offset(14, 32), const Duration(milliseconds: 1010));
    pad.up(4, const Duration(milliseconds: 1040));
    pad.up(5, const Duration(milliseconds: 1060));
    expect(events.skip(5).map((e) => e.$3), [0, 4, 0]);
  });

  testWidgets(
    'Committed words use bounded writes and retain each Unicode key edge',
    (t) async {
      final writes = <List<int>>[];
      final remote = Rfb(const Stream.empty(), writes.add, (_, _, _) {});
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemoteKeyboard(
              remote.chord,
              () {},
              typeKeys: remote.typeKeys,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final controller = t
          .widget<TextField>(find.byType(TextField))
          .controller!;
      const phrase = 'confirm';
      controller.text = phrase;
      expect(writes, hasLength(1));
      final more = 'π😀\n\t${'Z' * 70}';
      controller.text = more;
      expect(writes, hasLength(3));
      final binary = ByteData.sublistView(
        Uint8List.fromList(writes.expand((w) => w).toList()),
      );
      int offset = 0;
      for (final rune in (phrase + more).runes) {
        for (final edge in [1, 0]) {
          expect(binary.getUint8(offset), 4);
          expect(binary.getUint8(offset + 1), edge);
          expect(binary.getUint32(offset + 4), keyForRune(rune));
          offset += 8;
        }
      }
      expect(binary.lengthInBytes, offset);
      expect(writes.every((w) => w.length <= 1024), isTrue);
      remote.close();
    },
  );

  test(
    'Idle phone sharing avoids empty traffic and an unused RGBA framebuffer',
    () async {
      bool newSample = true;
      int stops = 0, requests = 0, frames = 0, samples = 0;
      final share = PhoneShare(
        start: () async {},
        nextFrame: () async {
          samples++;
          if (!newSample) return null;
          newSample = false;
          return (width: 666, height: 1440, jpeg: Uint8List(25000));
        },
        stop: () => stops++,
        status: (_) {},
      );
      final port = await share.listen(InternetAddress.loopbackIPv4, port: 0);
      addTearDown(share.close);
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(socket.destroy);
      final first = Completer<void>(), second = Completer<void>();
      late Rfb remote;
      remote = Rfb(
        socket,
        (bytes) {
          if (bytes.first == 3) requests++;
          socket.add(bytes);
        },
        (bytes, w, h) {
          expect(bytes, isEmpty);
          expect(remote.changed, isEmpty);
          expect(remote.jpeg, hasLength(25000));
          if (++frames == 1) {
            first.complete();
          } else {
            second.complete();
            remote.close();
          }
        },
      )..phoneBroadcast = true;
      final run = remote.run(password: share.password);
      await first.future.timeout(const Duration(seconds: 3));
      expect(share.live, isTrue);
      final before = requests;
      await Future<void>.delayed(const Duration(milliseconds: 920));
      expect(requests - before, lessThanOrEqualTo(3));
      expect(samples, lessThanOrEqualTo(16));
      newSample = true;
      await second.future.timeout(const Duration(seconds: 2));
      await run;
      share.close();
      expect(stops, 1);
    },
  );

  testWidgets(
    'An approved broadcast survives the dialog and stops from the library',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      await t.pumpWidget(
        Screens(Library(await SharedPreferences.getInstance())),
      );
      await t.pumpAndSettle();
      final dynamic home = t.state(find.byType(Home));
      final Future<void> closed = home.sharePhone();
      await t.pumpAndSettle();
      expect(find.text('Continue in app'), findsNothing);
      // Stand in for a successful system picker without opening a LAN socket.
      int stops = 0;
      final share =
          PhoneShare(
              start: () async {},
              nextFrame: () async => null,
              stop: () => stops++,
              status: (_) {},
            )
            ..authenticated = true
            ..viewer = '192.0.2.1';
      final dynamic dialog = t.state(find.byType(SharePhone));
      dialog.broadcast = share;
      dialog.appOnly = true;
      dialog.message = 'Sharing';
      t.element(find.byType(SharePhone)).markNeedsBuild();
      await t.pumpAndSettle();
      await t.tap(find.text('Continue in app'));
      await t.pumpAndSettle();
      await closed;
      expect(find.byType(SharePhone), findsNothing);
      expect(share.live, isTrue);
      expect(find.textContaining('Sharing this app'), findsOneWidget);
      expect(find.text('Add your first server'), findsOneWidget);
      await t.tap(find.text('Stop sharing'));
      await t.pumpAndSettle();
      expect(share.live, isFalse);
      expect(stops, 1);
      expect(find.byType(SharingBar), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
}
