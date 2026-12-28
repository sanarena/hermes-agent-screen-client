import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/desktop_switcher.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/viewer.dart';

import 'previews_test.dart' show PreviewStub, fixture;

void main() {
  testWidgets('Desktop uses tiny stills from the current frame', (t) async {
    await t.runAsync(() async {
      final original = await decodeImageFromList(await fixture());
      final bytes = await smallStill(original);
      final ui.Image scaled = await decodeImageFromList(bytes!);
      expect(scaled.width, 162);
      expect(scaled.height, 102);
      expect(bytes.length, lessThan(131072));
      scaled.dispose();
      original.dispose();
    });
  });
  testWidgets(
    'Mac switcher focuses existing windows, handles removal and syncs toggle',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(440, 360);
      addTearDown(t.view.reset);
      final calls = <MethodCall>[];
      final binary = t.binding.defaultBinaryMessenger;
      binary.setMockMethodCallHandler(windows, (call) async {
        calls.add(call);
        return null;
      });
      binary.setMockMethodCallHandler(
        const MethodChannel('dev.hermesscreens/keys'),
        (call) async => null,
      );
      Future<void> native(String method, Object data) async {
        await binary.handlePlatformMessage(
          windows.name,
          windows.codec.encodeMethodCall(MethodCall(method, data)),
          (_) {},
        );
        await t.pumpAndSettle();
      }

      final bytes = (await t.runAsync(fixture))!;
      final s = Server('First', Uri.parse('https://one.test'), '', () {})
        ..locked = false;
      s.api.close();
      final fake = PreviewStub(bytes);
      s.api = fake;
      await t.pumpWidget(
        Screens.window(DesktopViewer('a', s, 'one', watch: true, start: false)),
      );
      await t.pumpAndSettle();
      expect(calls.first.method, 'subscribe');
      expect(calls.skip(1).every((e) => e.method == 'status'), isTrue);
      Future<void> state(bool enabled, {bool both = true}) => native('strip', {
        'enabled': enabled,
        'previews': true,
        'items': [
          {'id': 'a', 'title': 'Design', 'host': 'Studio'},
          if (both) {'id': 'b', 'title': 'Build', 'host': 'Lab'},
        ],
      });
      await state(true);
      await native('still', {'id': 'b', 'bytes': bytes});
      expect(find.byType(Image), findsOneWidget);
      await t.tap(find.text('Build'));
      expect(calls.last.method, 'focus');
      expect(calls.last.arguments, 'b');
      await t.tap(find.byTooltip('Screen library'));
      expect(calls.last.method, 'library');
      await t.tap(find.byTooltip('Hide screen switcher'));
      expect(calls.last.method, 'switcher');
      expect(calls.last.arguments, false);
      await state(false);
      expect(find.text('Build'), findsNothing);
      await t.tap(find.byTooltip('Show screen switcher'));
      expect(calls.last.arguments, true);
      await state(true, both: false);
      expect(find.text('Design'), findsOneWidget);
      expect(find.text('Build'), findsNothing);
      expect(fake.seen, isEmpty);
      await t.pumpWidget(const SizedBox());
      fake.close();
    },
  );
}
