// Requires the isolated QA profile and focused test entry created by session_qa.dart.
// Run with tool/live_qa.sh. Credentials travel through a private pipe, never a build flag.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/viewer.dart';
import 'package:hermes_screens/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

class LiveBinding extends LiveTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  final binding = LiveBinding();
  testWidgets(
    'Test profile to real frames, shortcuts, hand-back and restored cache',
    (t) async {
      const profile = 'screens-qa-1227';
      const sample = 'Clipboard QA • π / café';
      final config = jsonDecode(File('.local.json').readAsStringSync());
      final parts = (config['HERMES_HOSTS'] as String)
          .split(',')
          .first
          .split('|');
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final server = library.add(
        'Lab',
        Uri.parse('https://${parts[1]}:9120'),
        parts.last,
      );
      String clipboard = sample;
      final messenger = binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('dev.hermesscreens/keys'),
        (call) async => null,
      );
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'];
        }
        if (call.method == 'Clipboard.getData') return {'text': clipboard};
        return null;
      });
      Future<void> waitFor(bool Function() check, String message) async {
        final start = Stopwatch()..start();
        while (!check()) {
          if (start.elapsed.inSeconds > 28) fail(message);
          await t.pump(const Duration(milliseconds: 100));
        }
        await t.pump(const Duration(milliseconds: 200));
      }

      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      await t.tap(find.text('Sign in'));
      await t.pumpAndSettle();
      final password = File(Platform.environment['HERMES_QA_PIPE']!)
          .readAsStringSync()
          .trim();
      await t.enterText(find.byType(TextField).last, password);
      await t.tap(find.text('Sign in').last);
      await waitFor(
        () => server.running.contains(profile),
        'QA screen unavailable',
      );
      final rpc = await server.gateway();
      final status = await rpc.call('display.status', profile);
      expect(status['lease']['holder'], 'agent');
      await waitFor(
        () => find.text(profile).evaluate().isNotEmpty,
        'No test card',
      );
      await t.ensureVisible(find.text(profile));
      await t.tap(find.text(profile));
      await waitFor(
        () => find.text('Hand back').evaluate().isNotEmpty,
        'Takeover failed',
      );
      await waitFor(
        () => find
            .byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is ScreenPainter,
            )
            .evaluate()
            .isNotEmpty,
        'No image',
      );
      Future<void> command(LogicalKeyboardKey key) async {
        await t.sendKeyDownEvent(
          LogicalKeyboardKey.metaLeft,
          platform: 'macos',
        );
        await t.sendKeyEvent(key, platform: 'macos');
        await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft, platform: 'macos');
        await t.pump(const Duration(milliseconds: 400));
      }

      await command(LogicalKeyboardKey.keyA);
      await command(LogicalKeyboardKey.keyV);
      await t.pump(const Duration(seconds: 3));
      clipboard = '';
      await command(LogicalKeyboardKey.keyA);
      await command(LogicalKeyboardKey.keyC);
      await waitFor(() => clipboard == sample, 'Copy did not match paste');
      const second = 'screens-qa-1227b';
      await t.tap(find.byTooltip('Screen library'));
      await t.pump(const Duration(milliseconds: 500));
      await t.ensureVisible(find.text(second));
      await t.tap(find.text(second));
      await waitFor(
        () => find.text('Hand back').evaluate().isNotEmpty,
        'Second connection failed',
      );
      expect(rpc.events.length, 2);
      final firstState = await rpc.call('display.status', profile);
      expect(firstState['lease']['holder'], 'human');
      expect(
        (await rpc.call('display.status', second))['lease']['holder'],
        'human',
      );
      clipboard = 'Second isolated screen';
      await command(LogicalKeyboardKey.keyA);
      await command(LogicalKeyboardKey.keyV);
      await t.pump(const Duration(seconds: 2));
      await t.tap(find.text(profile).last);
      await t.pump(const Duration(milliseconds: 300));
      expect(
        (await rpc.call('display.status', profile))['lease']['epoch'],
        firstState['lease']['epoch'],
      );
      clipboard = '';
      await command(LogicalKeyboardKey.keyA);
      await command(LogicalKeyboardKey.keyC);
      await waitFor(
        () => clipboard == sample,
        'Input crossed between profiles',
      );
      await t.pump(const Duration(seconds: 21));
      expect(
        (await rpc.call('display.status', second))['lease']['holder'],
        'agent',
      );
      await t.tap(find.text(second).last);
      await waitFor(
        () => find.text('Hand back').evaluate().isNotEmpty,
        'Auto return failed',
      );
      expect(
        (await rpc.call('display.status', second))['lease']['holder'],
        'human',
      );
      await t.tap(find.text(profile).last);
      await t.pump(const Duration(milliseconds: 500));
      await t.tap(find.byTooltip('Disconnect'));
      await waitFor(
        () =>
            rpc.events.length == 1 &&
            find.text('Hand back').evaluate().isNotEmpty,
        'Other screen lost',
      );
      expect(
        (await rpc.call('display.status', profile))['lease']['holder'],
        'agent',
      );
      await command(LogicalKeyboardKey.keyA);
      await command(LogicalKeyboardKey.keyC);
      await waitFor(
        () => clipboard == 'Second isolated screen',
        'Second clipboard mismatch',
      );
      await t.tap(find.byTooltip('Disconnect'));
      await waitFor(
        () => find.text('Hand back').evaluate().isEmpty,
        'Close failed',
      );
      expect(
        (await rpc.call('display.status', profile))['lease']['holder'],
        'agent',
      );
      expect(
        (await rpc.call('display.status', second))['lease']['holder'],
        'agent',
      );
      await t.pumpWidget(const SizedBox());
      final restored = Library(prefs);
      expect(restored.servers.single.running, contains(profile));
      expect(restored.servers.single.names, contains(profile));
      await waitFor(
        () => restored.servers.single.fresh,
        'Restored login failed',
      );
      (await restored.servers.single.gateway()).close();
      restored.servers.single.api.close();
      rpc.close();
      server.api.close();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
