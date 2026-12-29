import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/rendering.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/peer_cursor.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:hermes_screens/peer_stream.dart';
import 'package:hermes_screens/remote_cursor.dart';
import 'package:hermes_screens/session.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PhoneProbe extends PeerStream {
  @override
  final bool separateCursor;
  @override
  bool get macHost => true;
  @override
  bool get allowControl => true;

  @override
  Future<void> get stopped => Future.value();
  PhoneProbe(DirectDevice device, this.separateCursor)
    : super(device, (_, _, _) {}) {
    width = 1920;
    height = 1080;
  }
  final moves = <(int, int, int)>[];
  @override
  void pointer(int x, int y, int buttons, {bool dragging = false}) {
    moves.add((x, y, buttons));
    if (dragging) drags.add((x, y, buttons));
  }

  final drags = <(int, int, int)>[];
}

void main() {
  test('Only a capable Mac offering control can separate the pointer', () {
    final flags = {'platform': 'macos', 'control': true, 'cursorShape': 1};
    expect(PeerCapabilities(flags).separateCursor, isTrue);
    for (final change in [
      {'platform': 'linux'},
      {'control': false},
      {'cursorShape': 2},
      {'cursorShape': null},
    ]) {
      expect(PeerCapabilities({...flags, ...change}).separateCursor, isFalse);
    }
    expect(PeerCapabilities({'control': true}).separateCursor, isFalse);
  });
  test(
    'WebRTC cursor frame keeps hotspot and alpha and rejects invalid sizes',
    () {
      final packet = [
        72,
        83,
        67,
        1,
        2,
        1,
        1,
        0,
        20,
        0,
        0,
        128,
        255,
        255,
        255,
        255,
      ];
      final shape = peerCursor(Uint8List.fromList(packet))!;
      expect((shape.width, shape.height, shape.hotX, shape.hotY), (2, 1, 1, 0));
      expect(shape.rgba, packet.skip(8));
      for (final bad in <List<int>>[
        [],
        packet.sublist(1),
        packet.sublist(0, 15),
        [...packet, 0],
        [...packet]..[3] = 2,
        [...packet]..[6] = 2,
        [...packet]..[7] = 1,
        [72, 83, 67, 1, 97, 1, 0, 0, ...List.filled(388, 0)],
        [72, 83, 67, 1, 0, 0, 0, 0],
      ]) {
        expect(peerCursor(Uint8List.fromList(bad)), isNull);
      }
    },
  );
  test('Touch drag events are opt-in for Mac hosts with control', () {
    final mac = {'platform': 'macos', 'control': true, 'touchDrag': true};
    expect(PeerCapabilities(mac).touchDrag, isTrue);
    for (final flags in [
      {'control': false},
      {'touchDrag': null},
      {'platform': 'linux'},
      {'platform': 'android'},
    ]) {
      expect(PeerCapabilities({...mac, ...flags}).touchDrag, isFalse);
    }
  });
  for (final separate in [false, true]) {
    testWidgets(
      'Simulated iPhone viewer WebRTC movement, separate cursor = $separate',
      (t) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(390, 844);
        addTearDown(t.view.reset);
        addTearDown(() {
          debugDefaultTargetPlatformOverride = null;
        });
        SharedPreferences.setMockInitialValues({});
        final uri = Uri.parse('rtc://test.invalid:5943');
        final d = DirectDevice(DeviceKind.rtc, uri);
        final server = Server('Sample', uri, '', () {}, device: d);
        final key = GlobalKey();
        late Session s;
        await t.pumpWidget(
          MaterialApp(
            home: RepaintBoundary(
              key: key,
              child: Viewer(
                server,
                'Desktop',
                start: false,
                watch: false,
                onStatus: (v) => s = v,
                onClose: (_) {},
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final peer = PhoneProbe(d, separate);
        s.rfb = peer;
        s.active = true;
        s.control = true;
        s.update();
        await t.pumpAndSettle();
        expect(s.canSend, isTrue);
        expect(
          find.byType(RemoteCursorLayer),
          separate ? findsOneWidget : findsNothing,
        );
        Future<Uint8List> picture() async {
          final img =
              await (key.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage(pixelRatio: 1);
          final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
          img.dispose();
          return data!.buffer.asUint8List();
        }

        final orig = (await t.runAsync(picture))!;
        final gesture = await t.startGesture(const Offset(145, 410));
        await t.pump(const Duration(milliseconds: 6));
        await gesture.moveBy(const Offset(26, -15));
        await t.pump(const Duration(milliseconds: 16));
        final moved = (await t.runAsync(picture))!;
        int pixels = 0;
        for (int i = 4 * 390 * 270; i < 4 * 390 * 550; i += 4) {
          if (orig[i] != moved[i] ||
              orig[i + 1] != moved[i + 1] ||
              orig[i + 2] != moved[i + 2]) {
            pixels++;
          }
        }
        expect(peer.moves.length, greaterThan(1));
        if (separate) {
          expect(pixels, greaterThan(10));
        } else {
          expect(pixels, 0);
        }
        await gesture.up();
        // An ordinary double tap remains two clicks. With movement on
        // the second contact, the held button is explicitly a drag.
        const touch = Offset(145, 410);
        Future<void> tapAt(int ms) async {
          final g = await t.createGesture();
          await g.down(touch, timeStamp: Duration(milliseconds: ms));
          await g.up(timeStamp: Duration(milliseconds: ms + 40));
        }

        peer.moves.clear();
        await tapAt(1000);
        await tapAt(1160);
        expect(peer.drags, isEmpty);
        expect(peer.moves.where((e) => e.$3 == 1), hasLength(2));
        await tapAt(1850);
        final second = await t.createGesture();
        await second.down(touch, timeStamp: const Duration(milliseconds: 2010));
        await second.moveBy(
          const Offset(15, 9),
          timeStamp: const Duration(milliseconds: 2040),
        );
        await second.moveBy(
          const Offset(9, 8),
          timeStamp: const Duration(milliseconds: 2045),
        );
        await second.up(timeStamp: const Duration(milliseconds: 2050));
        expect(peer.drags.length, greaterThanOrEqualTo(2));
        expect(peer.drags.every((event) => event.$3 == 1), isTrue);
        expect(peer.drags.first.$1, lessThan(peer.drags.last.$1));
        expect(peer.moves.last, (peer.drags.last.$1, peer.drags.last.$2, 0));
        await t.pumpWidget(const SizedBox());
        await t.pumpAndSettle();
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }
}
