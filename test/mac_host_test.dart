import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/host_panel.dart';
import 'package:hermes_screens/mac_host_plan.dart';
import 'package:hermes_screens/desktop_login_item.dart';
import 'package:hermes_screens/peer_desktop.dart';
import 'package:hermes_screens/peer_host.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends PeerHost {
  final starts = <(bool, bool, bool)>[];
  @override
  Future<void> start({
    required bool control,
    String? source,
    bool remote = true,
    bool remember = false,
    bool keepReady = false,
    bool restoring = false,
  }) async {
    starts.add((control, remote, restoring));
  }
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const plan = MacHostPlan(true, false, false);
  setUp(() {
    SharedPreferences.setMockInitialValues({MacHostPlan.key: plan.encode()});
    messenger.setMockMethodCallHandler(
      hostPlatform,
      (call) async => call.method == 'hostingAvailable' ? true : null,
    );
  });
  tearDown(() => messenger.setMockMethodCallHandler(hostPlatform, null));
  Future<void> event(String name) async {
    final done = Completer<void>();
    await messenger.handlePlatformMessage(
      hostPlatform.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(name)),
      (_) => done.complete(),
    );
    await done.future;
  }

  test(
    'Capture readiness is explicit and independent of permanent pairing',
    () {
      const ready = MacHostPlan(true, true, false, keepReady: true);
      expect(MacHostPlan.read(ready.encode())!.keepReady, isTrue);
      expect(MacHostPlan.read('[true,true,true]')!.keepReady, isFalse);
      expect(MacHostPlan.read(ready.encode(), display: true), isNull);
      expect(
        MacHostPlan.read(
          '[true,true,true,"display","Monitor"]',
          display: true,
        )!.keepReady,
        isFalse,
      );
    },
  );
  test('Only explicit, well formed choices can restore a host', () {
    for (final value in [
      null,
      '',
      'true',
      '[true,true]',
      '[true,true,1]',
      '[true,true,true,null]',
    ]) {
      expect(MacHostPlan.read(value), isNull);
    }
    expect(MacHostPlan.read(plan.encode())?.encode(), plan.encode());
  });
  test(
    'Pause and quit preserve preferences. Menu Stop cancels future restoration',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final host = _Host()..initializeDesktop(prefs, display: false);
      await Future<void>.delayed(Duration.zero);
      expect(host.starts, [(true, false, true)]);
      expect(host.permanently, isFalse);
      await event('pauseHosting');
      expect(host.running, isFalse);
      expect(host.waiting, isTrue);
      await event('resumeHosting');
      expect(host.starts, hasLength(2));
      host.dispose();
      final again = _Host()..initializeDesktop(prefs, display: false);
      addTearDown(again.dispose);
      await Future<void>.delayed(Duration.zero);
      expect(again.starts, hasLength(1));
      await event('stop');
      await event('resumeHosting');
      expect(again.starts, hasLength(1));
      expect(prefs.containsKey(MacHostPlan.key), isFalse);
    },
  );
  test('Stop wins over a delayed availability check', () async {
    final ready = Completer<bool>();
    messenger.setMockMethodCallHandler(hostPlatform, (_) => ready.future);
    final host = _Host()
      ..initializeDesktop(
        await SharedPreferences.getInstance(),
        display: false,
      );
    addTearDown(host.dispose);
    host.stop();
    ready.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(host.starts, isEmpty);
    expect(host.waiting, isFalse);
  });
  testWidgets('Unavailable Mac waits and offers a way to stop retrying', (
    t,
  ) async {
    messenger.setMockMethodCallHandler(hostPlatform, (_) async => false);
    final host = _Host()
      ..initializeDesktop(
        await SharedPreferences.getInstance(),
        display: false,
      );
    addTearDown(host.dispose);
    await t.pumpWidget(
      MaterialApp(home: Scaffold(body: HostingBar(host, () {}))),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('unlock'), findsOneWidget);
    await t.tap(find.text('Stop hosting'));
    await t.pump(const Duration(seconds: 11));
    expect(host.starts, isEmpty);
    expect(find.text('Stop hosting'), findsNothing);
  });
  testWidgets(
    'Login item reflects system approval and changes independently of hosting',
    (t) async {
      final calls = <Object?>[];
      messenger.setMockMethodCallHandler(hostPlatform, (call) async {
        calls.add(call.arguments);
        return call.arguments == true ? 'approval' : 'disabled';
      });
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.macOS),
          home: const Scaffold(body: DesktopLoginItem()),
        ),
      );
      await t.pumpAndSettle();
      expect(calls, [null]);
      await t.tap(find.text('Open at login'));
      await t.pumpAndSettle();
      expect(find.text('Open Login Items'), findsOneWidget);
      await t.tap(find.text('Open at login'));
      await t.pumpAndSettle();
      expect(calls, [null, true, false]);
      expect(find.text('Open Login Items'), findsNothing);
    },
  );
}
