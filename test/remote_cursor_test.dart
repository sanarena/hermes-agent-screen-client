import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/frame.dart';
import 'package:hermes_screens/remote_cursor.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/streaming.dart';
import 'package:hermes_screens/trackpad.dart';

List<int> update(
  int encoding,
  int w,
  int h,
  List<int> data, {
  int x = 0,
  int y = 0,
}) => [
  0,
  0,
  0,
  1,
  ...(ByteData(12)
        ..setUint16(0, x)
        ..setUint16(2, y)
        ..setUint16(4, w)
        ..setUint16(6, h)
        ..setInt32(8, encoding))
      .buffer
      .asUint8List(),
  ...data,
];

Stream<List<int>> fragmented(List<int> messages) => Stream.fromIterable(
  [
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
    ...messages,
  ].map((e) => [e]),
);

void main() {
  for (final reduced in [false, true]) {
    test(
      'fragmented cursor updates, watch and hidden, RGB565=$reduced',
      () async {
        final red = reduced ? [0, 248] : [255, 0, 0, 0];
        final masked = update(
          -239,
          9,
          2,
          [for (int p = 0; p < 18; p++) ...red, 128, 128, 64, 0],
          x: 8,
          y: 1,
        );
        const color = [15, 95, 47, 128];
        final alpha = update(-314, 1, 1, [0, 0, 0, 0, ...color]);
        final zipped = ZLibEncoder().convert([0, ...color]);
        final messages = [
          ...update(0, 1, 1, List.filled(red.length, 0)),
          ...masked, ...masked, ...alpha,
          ...update(-314, 1, 1, [
            0,
            0,
            0,
            16,
            0,
            0,
            0,
            zipped.length,
            ...zipped,
          ]),
          ...update(-239, 0, 0, []),
          ...masked, // late packet after handing control back
          ...update(0, 1, 1, red),
        ];
        final shapes = <CursorShape?>[];
        final writes = <List<int>>[];
        var frames = 0;
        late Rfb remote;
        remote = Rfb(fragmented(messages), writes.add, (bytes, _, _) {
          if (++frames == 1) {
            remote.changed.clear();
            remote.localPointer(true);
          } else {
            expect(bytes, [255, 0, 0, 255]);
            remote.close();
          }
        });
        remote.meter = StreamMeter()
          ..mode = reduced ? StreamMode.economy : StreamMode.quality;
        remote.onCursor = (shape) {
          expect(remote.changed, isEmpty);
          expect(remote.pixels.single, 0xff000000);
          shapes.add(shape);
          if (shape?.hidden == true) remote.localPointer(false);
        };
        await remote.run();
        expect(frames, 2);
        expect(writes.where((m) => m.first == 2).map((m) => m[3]), [4, 6, 4]);
        expect(shapes, hasLength(4));
        final first = shapes.first!;
        expect([first.hotX, first.hotY], [8, 1]);
        for (int p = 0; p < 18; p++) {
          expect(
            first.rgba.sublist(p * 4, p * 4 + 4),
            [0, 8, 10].contains(p) ? [255, 0, 0, 255] : [0, 0, 0, 0],
          );
        }
        expect(shapes[1]!.rgba, color);
        expect(shapes[2]!.hidden, isTrue);
        expect(shapes.last, isNull);
      },
    );
  }

  test('oversized shape rejected before reading pixel data', () async {
    final rfb = Rfb(
      fragmented(update(-314, 1025, 1, [])),
      (_) {},
      (_, _, _) {},
    );
    await expectLater(rfb.run(), throwsFormatException);
  });

  testWidgets('Mac cursor updates under stationary mouse only over desktop', (
    t,
  ) async {
    const channel = MethodChannel('dev.hermesscreens/keys');
    final calls = <MethodCall>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return null;
    });
    final pad = Trackpad((_, _, _) {}, () {})
      ..layout(const Size(400, 200), const Size.square(400));
    final value = ValueNotifier<CursorShape?>(
      CursorShape(2, 2, 1, 0, Uint8List(16)),
    );
    await t.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.square(
            dimension: 400,
            child: RemoteCursorLayer(cursor: value, pad: pad, native: true),
          ),
        ),
      ),
    );
    final mouse = await t.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(5, 5));
    await t.pump();
    expect(calls, isEmpty);
    await mouse.moveTo(const Offset(100, 190));
    await mouse.moveTo(const Offset(101, 190));
    await t.pump();
    expect(calls.single.method, 'cursorShape');
    expect(calls.single.arguments['x'], 1);
    value.value = CursorShape(3, 2, 0, 1, Uint8List(24));
    await t.pump();
    expect(calls, hasLength(2));
    expect(calls.last.arguments['y'], 1);
    await mouse.moveTo(const Offset(200, 350));
    value.value = CursorShape(0, 0, 0, 0, Uint8List(0));
    await t.pump();
    expect(calls, hasLength(2));
    await mouse.removePointer();
  });

  test(
    'cursor raster follows hotspot at zoom and respects hidden shapes',
    () async {
      const area = Size.square(100);
      final pad = Trackpad((_, _, _) {}, () {})
        ..layout(area, area)
        ..enabled = true;
      int repaints = 0;
      pad.camera.addListener(() => repaints++);
      pad.mouse(const Offset(48, 50), 0);
      pad.tick(0.01);
      expect(repaints, 0);
      pad.setZoom(2);
      expect(repaints, 1);
      expect(pad.local, const Offset(50, 50));
      final shape = CursorShape(
        3,
        2,
        1,
        1,
        Uint8List.fromList([
          for (int i = 0; i < 6; i++) ...[15, 95, 47, 128],
        ]),
      );
      final bitmap = await DesktopFrame.decode(shape.rgba, 3, 2);
      Future<Uint8List> render(CursorShape shape, ui.Image? sprite) async {
        final recorder = ui.PictureRecorder();
        CursorPainter(pad, shape, sprite).paint(Canvas(recorder), area);
        final picture = recorder.endRecording();
        final image = await picture.toImage(100, 100);
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        image.dispose();
        picture.dispose();
        return data!.buffer.asUint8List();
      }

      int covered(Uint8List data) {
        int count = 0;
        for (int i = 3; i < data.length; i += 4) {
          if (data[i] != 0) count++;
        }
        return count;
      }

      final atTwo = await render(shape, bitmap);
      pad.setZoom(4);
      final data = await render(shape, bitmap);
      expect(covered(data), greaterThan(covered(atTwo)));
      expect(covered(data), 24);
      final offset = (48 * 100 + 48) * 4;
      expect(data.sublist(offset - 4, offset + 4), [
        0,
        0,
        0,
        0,
        15,
        95,
        47,
        128,
      ]);
      pad.showPointer = true;
      pad.setZoom(1);
      final phone = await render(shape, bitmap);
      expect(phone[(50 * 100 + 48) * 4 + 3], greaterThan(0));
      pad.setZoom(6);
      final enlarged = await render(shape, bitmap);
      expect(covered(enlarged), greaterThan(covered(phone)));
      expect(enlarged[(50 * 100 + 50) * 4 + 3], greaterThan(0));
      pad.setZoom(1);
      expect(await render(shape, bitmap), phone);
      final hidden = await render(CursorShape(0, 0, 0, 0, Uint8List(0)), null);
      expect(hidden.any((p) => p != 0), isFalse);
      bitmap.dispose();
      pad.dispose();
    },
  );
}
