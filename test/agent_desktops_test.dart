import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('Gateway URLs preserve TLS and only use cleartext on loopback', () {
    Uri parse(String host) => deviceAddress(host, DeviceKind.openclaw);
    expect(parse('gateway.example').port, 18789);
    expect(parse('wss://gateway.example').port, 443);
    expect(parse('https://gateway.example:443'), parse('gateway.example:443'));
    for (final value in [
      '127.0.0.1:18789',
      'ws://[::1]:18789',
      'wss://localhost:18789',
      'gateway.example:18789',
    ]) {
      final uri = parse(value);
      expect(parse(uri.toString()), uri);
    }
    for (final value in [
      'ws://gateway.example',
      'gateway.example?token=sample',
      'https://user@gateway.example',
      'https://gateway.example/control',
      'gateway.example:0',
    ]) {
      expect(() => parse(value), throwsA(isA<Problem>()));
    }
    expect(
      deviceAddress('host.example', DeviceKind.agentZero).toString(),
      'agentzero://host.example:22',
    );
  });

  test('Desktop targets and SSH logins survive a restart without plaintext credentials', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final library = Library(prefs);
    for (final (kind, id) in [
      (DeviceKind.openclaw, 'gateway'),
      (DeviceKind.openclaw, 'node:two'),
      (DeviceKind.agentZero, 'dev'),
    ]) {
      final uri = deviceAddress('desktop.example', kind);
      expect(library.alreadySaved(uri, null, id), isFalse);
      final card = library.add(
        id,
        uri,
        'pin',
        device: DirectDevice(
          kind,
          uri,
          username: id,
          keyAuth: kind == DeviceKind.agentZero,
        ),
      );
      await card.unlockDevice('private-$id', remember: true);
      expect(library.alreadySaved(uri, null, id), isTrue);
    }
    expect(prefs.getString('servers'), isNot(contains('private-')));
    final restored = Library(prefs);
    for (final card in restored.servers) {
      await card.restoringPassword;
      expect(card.device!.password, 'private-${card.account}');
      expect(card.ssh, isFalse);
      expect(card.locked, isFalse);
    }
    expect(restored.servers.map((s) => s.previewId).toSet(), hasLength(3));
    expect(restored.servers.last.device!.keyAuth, isTrue);
  });

  for (final option in [
    'OpenClaw · Gateway',
    'Agent Zero · Desktop over SSH',
  ]) {
    testWidgets('Small phone offers $option separately from classic VNC', (
      t,
    ) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      await t.pumpWidget(
        Screens(Library(await SharedPreferences.getInstance())),
      );
      for (final title in [
        'Add your first server',
        'Hermes Agent Screens',
        option,
      ]) {
        await t.tap(find.text(title).last);
        await t.pumpAndSettle();
      }
      expect(find.text('VNC password'), findsNothing);
      expect(find.text('Continue'), findsOneWidget);
      if (option.startsWith('OpenClaw')) {
        await t.enterText(find.byType(TextField).first, '127.0.0.1:18789');
        await t.pumpAndSettle();
        expect(find.text('Gateway token'), findsOneWidget);
        expect(find.text('Find desktops'), findsOneWidget);
        expect(find.text('Remember pairing'), findsOneWidget);
      } else {
        expect(find.text('Docker host SSH address'), findsOneWidget);
      }
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
    });
  }
}
