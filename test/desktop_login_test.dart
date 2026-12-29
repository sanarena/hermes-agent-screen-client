import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/desktop_login_item.dart';
import 'package:hermes_screens/host_panel.dart';
import 'package:hermes_screens/mac_host_plan.dart';
import 'package:hermes_screens/peer_desktop.dart';
import 'package:hermes_screens/peer_host.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Host extends PeerHost {
  bool fail = true;
  @override
  bool running = false;
  @override
  String get pin => '00' * 32;
  @override
  MacHostPlan? savedHost;

  @override
  Future<void> start({
    required bool control,
    String? source,
    bool remote = true,
    bool remember = false,
    bool keepReady = false,
    bool restoring = false,
  }) async {
    if (fail) throw PlatformException(code: 'denied');
    running = true;
    if (remember) savedHost = MacHostPlan(control, remote, true);
    notifyListeners();
  }

  @override
  void stop() {
    running = false;
    savedHost = null;
    notifyListeners();
  }
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const question = 'Open ScreenRobin at login?';
  final changes = <bool>[];
  var status = '';
  setUp(() {
    changes.clear();
    status = 'disabled';
    SharedPreferences.setMockInitialValues({});
    messenger.setMockMethodCallHandler(hostPlatform, (call) async {
      if (call.method != 'loginItem') return null;
      if (call.arguments case final bool enabled) {
        changes.add(enabled);
        if (status == 'error') return status;
        status = enabled ? 'enabled' : 'disabled';
      }
      return status;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(hostPlatform, null));

  testWidgets('Only a successful explicit host start offers login, once', (
    t,
  ) async {
    final host = _Host();
    addTearDown(host.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.macOS),
        home: Scaffold(body: HostPanel(host)),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(String label) async {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }

    expect(find.text(question), findsNothing);
    await tap('Start hosting');
    expect(find.text(question), findsNothing);
    host.fail = false;
    await tap('Start hosting');
    expect(find.text(question), findsOneWidget);
    expect(find.textContaining('also start hosting'), findsOneWidget);
    expect(changes, isEmpty);
    await tap('No thanks');
    expect(host.running, isTrue);
    await tap('Stop hosting');
    await tap('Start hosting');
    expect(find.text(question), findsNothing);
    expect(changes, isEmpty);
  }, skip: !Platform.isMacOS);

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    for (final response in [
      'yes',
      'no',
      'dismiss',
      'manual',
      'enabled',
      'conflict',
      'error',
    ]) {
      testWidgets('$platform login offer · $response', (t) async {
        final key = GlobalKey<DesktopLoginItemState>();
        Future<void> open() async {
          await t.pumpWidget(
            MaterialApp(
              theme: ThemeData(platform: platform),
              home: Scaffold(body: DesktopLoginItem(key: key)),
            ),
          );
          await t.pumpAndSettle();
        }

        Future<void> tap(Finder item) async {
          await t.tap(item);
          await t.pumpAndSettle();
        }

        if (response == 'enabled' || response == 'conflict') status = response;
        await open();
        expect(find.text(question), findsNothing);
        if (response == 'manual') {
          await tap(find.text('Open at login'));
          await tap(find.text('Open at login'));
          expect(changes, [true, false]);
        }
        final offer = key.currentState!.offer(resumesHosting: false);
        await t.pumpAndSettle();
        if (['enabled', 'conflict', 'manual'].contains(response)) {
          expect(find.text(question), findsNothing);
          await offer;
          return;
        }
        expect(find.text(question), findsOneWidget);
        expect(find.textContaining('still choose'), findsOneWidget);
        expect(changes, isEmpty);
        if (response == 'dismiss') {
          await t.tapAt(const Offset(2, 2));
          await t.pumpAndSettle();
        } else if (response == 'no') {
          await tap(find.text('No thanks'));
        } else {
          if (response == 'error') status = 'error';
          await tap(find.widgetWithText(FilledButton, 'Open at login'));
          expect(changes, [true]);
          if (response == 'error') {
            expect(find.textContaining('folder permissions'), findsOneWidget);
            expect(
              t.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
              isFalse,
            );
            status = 'disabled';
          } else {
            expect(
              t.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
              isTrue,
            );
            await tap(find.text('Open at login'));
            expect(changes, [true, false]);
          }
        }
        await offer;
        if (response == 'no' || response == 'dismiss') expect(changes, isEmpty);
        await t.pumpWidget(const SizedBox.shrink());
        await open();
        final again = key.currentState!.offer(resumesHosting: false);
        await t.pumpAndSettle();
        expect(find.text(question), findsNothing);
        await again;
      });
    }
  }
}
