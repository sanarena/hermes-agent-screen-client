// Exercise the phone keyboard widget against a real test display. Uses the
// focused GTK field from tool/session_qa.dart, never the default profile.
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/remote_cursor.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:hermes_screens/session.dart';

import 'live_viewer.dart' show LiveBinding;

void main() {
  final binding = LiveBinding();
  SharedPreferences.setMockInitialValues({});
  testWidgets('Keyboard commits text to a remote GTK entry and reads it back', (
    t,
  ) async {
    final config = jsonDecode(File('.local.json').readAsStringSync());
    final parts = (config['HERMES_HOSTS'] as String)
        .split(',')
        .first
        .split('|');
    final api = Hermes(address(parts[1]), parts.last, {}, (_) async {});
    const profile = 'screens-qa-1227';
    Rpc? rpc;
    Session? s;
    try {
      await api.login(
        'admin',
        File(Platform.environment['HERMES_QA_PIPE']!).readAsStringSync(),
      );
      final channel = rpc = await api.gateway();
      final status = await channel.call('display.status', profile);
      expect(status['profile'], profile);
      expect(status['lease']['holder'], 'agent');
      final server = Server('QA', api.url, api.pin, () {})..locked = false;
      server.api.close();
      server.api = api;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await binding.setSurfaceSize(const Size(428, 926));
      final inset = ValueNotifier<double>(0);
      await t.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<double>(
            valueListenable: inset,
            builder: (c, h, child) => MediaQuery(
              data: MediaQuery.of(c)
                  .copyWith(viewInsets: EdgeInsets.only(bottom: h)),
              child: child!,
            ),
            child: Viewer(
              server,
              profile,
              start: false,
              watch: false,
              onStatus: (session) => s = session,
              onClose: (_) {},
              toggleSwitcher: () {},
            ),
          ),
        ),
      );
      final timer = Stopwatch()..start();
      while (s?.canSend != true && timer.elapsed.inSeconds < 25) {
        await t.pump(const Duration(milliseconds: 100));
      }
      final screen = s!;
      expect(screen.canSend, isTrue);
      final cursor = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is CursorPainter,
      );
      Future<CursorPainter> hover(int x, int y, [CursorPainter? old]) async {
        screen.rfb!.pointer(x, y, 0);
        for (int i = 0; i < 60; i++) {
          await t.pump(const Duration(milliseconds: 100));
          if (cursor.evaluate().isEmpty) continue;
          final p = t.widget<CustomPaint>(cursor).painter! as CursorPainter;
          if (p.bitmap != null && !p.shape!.sameAs(old?.shape)) return p;
        }
        throw StateError('Expected a new remote pointer at ($x, $y)');
      }

      final arrow = await hover(100, 100);
      expect(arrow.pad.showPointer, isTrue);
      // Optional coordinates of the GTK entry on this particular display.
      final entry = Platform.environment['HERMES_QA_ENTRY']?.split(',');
      if (entry != null) {
        final text = await hover(
          int.parse(entry.first),
          int.parse(entry.last),
          arrow,
        );
        final returned = await hover(100, 100, text);
        expect(returned.shape!.sameAs(arrow.shape), isTrue);
      }
      await screen.transfer('keyboard test');
      await t.pump(const Duration(milliseconds: 450));
      final canvas = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is ScreenPainter,
      );
      final height = t.getSize(canvas).height;
      await t.tap(find.byTooltip('Keyboard'));
      inset.value = 340;
      await t.pump(const Duration(milliseconds: 450));
      expect(t.getSize(canvas).height, lessThan(height - 300));
      expect(find.byTooltip('Hide keyboard'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 150));
      expect(
        t.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
        reason: 'Open keyboard must focus the actual input field.',
      );
      final editor = t.widget<TextField>(find.byType(TextField)).controller!;
      Future<void> selectAll() async {
        await t.tap(find.text('Ctrl'));
        await t.pump(const Duration(milliseconds: 150));
        editor.text = 'a';
        await t.pump(const Duration(milliseconds: 250));
      }

      await selectAll();
      const sample = 'iPhone 123 café π';
      for (final r in sample.runes) {
        editor.text = String.fromCharCode(r);
        await t.pump(const Duration(milliseconds: 65));
      }
      editor.text = 'x';
      await t.pump(const Duration(milliseconds: 120));
      editor.clear();
      await t.pump(const Duration(milliseconds: 300));
      await selectAll();
      final copied = await screen.transfer(null, rich: true);
      expect(copied, sample);
      await t.tap(canvas);
      await t.pump(const Duration(milliseconds: 300));
      expect(
        t.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );

      await t.tap(find.byTooltip('Hide keyboard'));
      inset.value = 0;
      await t.pump(const Duration(milliseconds: 400));
      expect(t.getSize(canvas).height, height);
      await t.tap(find.byTooltip('Screen settings'));
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
      expect(find.text('Auto hand-back'), findsOneWidget);
      expect(find.text('20 seconds'), findsOneWidget);
      await screen.close();
      await t.pumpWidget(const SizedBox());
      (await server.gateway()).close();
      inset.dispose();
    } finally {
      debugDefaultTargetPlatformOverride = null;
      await binding.setSurfaceSize(null);
      await s?.close();
      rpc?.close();
      api.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
