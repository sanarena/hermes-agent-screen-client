// Run through tool/live_qa.sh after starting the disposable QA display.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'live_viewer.dart' show LiveBinding;

void main() {
  final binding = LiveBinding();
  testWidgets(
    'Open an existing Watch tab from the library, then switch away and back',
    (t) async {
      const profile = 'screens-qa-1227';
      final config = jsonDecode(File('.local.json').readAsStringSync());
      final parts = (config['HERMES_HOSTS'] as String)
          .split(',')
          .first
          .split('|');
      SharedPreferences.setMockInitialValues({'showPreviews': false});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final server = library.add('Lab', address(parts[1]), parts.last);
      const channel = windows;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => false,
      );
      Rpc? rpc;
      try {
        await server.api.login(
          'admin',
          File(Platform.environment['HERMES_QA_PIPE']!).readAsStringSync(),
        );
        server.locked = false;
        final gateway = rpc = await server.gateway();
        Future<String> holder() async {
          final result = await gateway.call('display.status', profile);
          expect(result['profile'], profile);
          expect(result['running'], true);
          return result['lease']['holder'];
        }

        expect(await holder(), 'agent');
        server.fresh = true;
        server.names[profile] = profile;
        server.running.add(profile);
        prefs.setInt('screen.${server.key}.$profile.delay', 5);
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(428, 926);
        await binding.setSurfaceSize(const Size(428, 926));
        await t.pumpWidget(Screens(library));
        Future<void> wait(Finder finder) async {
          for (int i = 0; i < 180; i++) {
            await t.pump(const Duration(milliseconds: 100));
            if (finder.evaluate().isNotEmpty) return;
          }
          fail('Missing $finder');
        }

        Future<void> tap(Finder finder) async {
          await wait(finder);
          await t.ensureVisible(finder);
          await t.tap(finder);
          await t.pump(const Duration(milliseconds: 300));
        }

        final card = find.byKey(ValueKey((server, profile)));
        final watch = find.descendant(
          of: card,
          matching: find.byTooltip('Watch'),
        );
        final handBack = find.text('Hand back');
        final libraryButton = find.byTooltip('Screen library');
        await tap(watch);
        await wait(find.text('Take over'));
        expect(await holder(), 'agent');
        final existing = t.state(find.byType(Viewer));
        await tap(libraryButton);
        await tap(card);
        await wait(handBack);
        expect(t.state(find.byType(Viewer)), same(existing));
        expect(await holder(), 'human');
        await tap(libraryButton);
        await t.pump(const Duration(seconds: 6));
        expect(await holder(), 'agent');
        await tap(find.text(profile).last);
        await wait(handBack);
        expect(await holder(), 'human');
        await tap(handBack);
        await wait(find.text('Take over'));
        await tap(libraryButton);
        await tap(find.text(profile).last);
        expect(await holder(), 'agent');
        await tap(libraryButton);
        await tap(card);
        await wait(handBack);
        expect(await holder(), 'human');
        await tap(find.byTooltip('Disconnect'));
        await wait(card);
        expect(await holder(), 'agent');
        if (Platform.isMacOS) {
          debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
          const keys = MethodChannel('dev.hermesscreens/keys');
          binding.defaultBinaryMessenger.setMockMethodCallHandler(
            keys,
            (_) async => null,
          );
          Future<void> send(String method, [bool key = false]) async {
            await binding.defaultBinaryMessenger.handlePlatformMessage(
              keys.name,
              keys.codec.encodeMethodCall(
                MethodCall(method, {'visible': true, 'key': key}),
              ),
              (_) {},
            );
            await t.pump(const Duration(milliseconds: 100));
          }

          await t.pumpWidget(
            MaterialApp(
              home: Viewer(server, profile, watch: true, start: false),
            ),
          );
          await wait(find.text('Take over'));
          await send('connect');
          expect(await holder(), 'agent');
          await send('focusState', true);
          await wait(handBack);
          expect(await holder(), 'human');
          await send('focusState', false);
          await t.pump(const Duration(seconds: 6));
          expect(await holder(), 'agent');
          await send('focusState', true);
          await wait(handBack);
          expect(await holder(), 'human');
          await tap(find.byTooltip('Disconnect'));
          expect(await holder(), 'agent');
        }
      } finally {
        await t.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
        await binding.setSurfaceSize(null);
        t.view.reset();
        rpc?.close();
        server.api.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
