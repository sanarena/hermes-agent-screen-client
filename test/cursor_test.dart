import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/desktop_cursor.dart';

void main() {
  testWidgets(
    'Hide only over a zoomed surface, restore on toolbar, fit and disconnect',
    (t) async {
      const channel = MethodChannel('dev.hermesscreens/keys');
      final events = <bool>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'zoomCursor');
        events.add(call.arguments as bool);
        return null;
      });
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      Widget viewer(bool zoom) => Center(
        child: DesktopCursor(
          zoomed: zoom,
          child: const SizedBox(width: 600, height: 400),
        ),
      );
      await t.pumpWidget(viewer(false));
      await mouse.moveTo(const Offset(320, 250));
      expect(events, isEmpty);
      await t.pumpWidget(viewer(true));
      await mouse.moveTo(const Offset(440, 250));
      await mouse.moveTo(const Offset(435, 250));
      expect(events, [true]);
      await mouse.moveTo(const Offset(425, 37));
      await t.pump();
      expect(events, [true, false]);
      await mouse.moveTo(const Offset(425, 200));
      await t.pumpWidget(viewer(false));
      await t.pumpWidget(viewer(true));
      await t.pumpWidget(const SizedBox());
      await mouse.removePointer();
      expect(events, [true, false, true, false, true, false]);
    },
  );
}
