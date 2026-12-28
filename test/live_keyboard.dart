// Exercise the phone keyboard widget against a real test display. Uses the
// focused GTK field from tool/session_qa.dart, never the default profile.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/remote_keyboard.dart';
import 'package:hermes_screens/session.dart';

import 'live_viewer.dart' show LiveBinding;

void main() {
  LiveBinding();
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
      final screen = s = Session(
        api,
        () async => channel,
        profile,
        (_, _, _) {},
        () {},
      );
      await screen.connect();
      expect(screen.canSend, isTrue);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              child: RemoteKeyboard((code, mods) {
                final rfb = screen.rfb!;
                for (final mod in mods) {
                  rfb.key(mod, true);
                }
                rfb.key(code, true);
                rfb.key(code, false);
                for (final mod in mods.reversed) {
                  rfb.key(mod, false);
                }
              }, () {}),
            ),
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 500));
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
      await t.pumpWidget(const SizedBox());
    } finally {
      await s?.close();
      rpc?.close();
      api.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
