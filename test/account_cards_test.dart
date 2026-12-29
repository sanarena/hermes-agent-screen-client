import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/rdp.dart';
import 'package:hermes_screens/session.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late SharedPreferences prefs;
  late Library library;
  final uri = deviceAddress('work.test', DeviceKind.rdp);
  final pin = 'a' * 64;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    library = Library(prefs);
  });

  test(
    'Existing cards keep their keys and previews alongside a second user',
    () async {
      final legacyKey = 'session-${digest('$uri|$pin')}';
      await prefs.setString(
        'servers',
        jsonEncode([
          {
            'url': uri.toString(),
            'pin': pin,
            'label': 'Work',
            'device': 'rdp',
            'username': 'dev',
            'stars': [Server.desktop],
          },
        ]),
      );
      await Server.storage.write(key: legacyKey, value: 'original');
      library = Library(prefs);
      final old = library.servers.single;
      await old.restoringPassword;
      expect(old.key, legacyKey);
      expect(
        old.previewId,
        digest(jsonEncode([uri.toString(), pin, 'rdp', 'dev', false])),
      );
      final second = library.add(
        'Work',
        uri,
        pin,
        device: DirectDevice(
          DeviceKind.rdp,
          uri,
          username: 'qa',
          fingerprint: pin,
        ),
      );
      await second.unlockDevice('separate', remember: true);
      final key = second.key;
      expect(key, isNot(legacyKey));
      expect(second.previewId, isNot(old.previewId));
      expect(library.alreadySaved(uri, null, 'dev', except: second), isTrue);
      expect(library.alreadySaved(uri, null, 'qa', except: second), isFalse);
      expect(library.alreadySaved(uri, null, 'DEV'), isFalse);
      expect(library.alreadySaved(uri, 'other-gateway', 'qa'), isFalse);
      expect(
        library.alreadySaved(
          deviceAddress('work.test:3390', DeviceKind.rdp),
          null,
          'qa',
        ),
        isFalse,
      );
      final previous = second.previewId;
      await second.configureRdp(
        RdpSignIn.automatic,
        'reviewer',
        'changed',
        remember: true,
      );
      second.rename('Review');
      expect(second.key, key);
      expect(second.previewId, isNot(previous));
      expect(prefs.getString('servers'), isNot(contains('changed')));
      final restored = Library(prefs);
      for (final s in restored.servers) {
        await s.restoringPassword;
      }
      expect(restored.servers.map((s) => s.key), [legacyKey, key]);
      expect(restored.servers.map((s) => s.device!.password), [
        'original',
        'changed',
      ]);
      expect(restored.servers.first.stars, contains(Server.desktop));
      expect(restored.servers.last.stars, isEmpty);
      restored.remove(restored.servers.first);
      await Future<void>.delayed(Duration.zero);
      expect(await Server.storage.read(key: legacyKey), isNull);
      expect(await Server.storage.read(key: key), 'changed');
      final remaining = Library(prefs).servers.single;
      await remaining.restoringPassword;
      expect(remaining.key, key);
      expect(remaining.device!.password, 'changed');
    },
  );

  test('SSH gateways, VeNCrypt and Hermes distinguish accounts at the same address', () async {
    for (final url in [
      deviceAddress('work.test', DeviceKind.ssh),
      deviceAddress('vencrypt://work.test', DeviceKind.linux),
      address('work.test'),
    ]) {
      final kind = switch (url.scheme) {
        'ssh' => DeviceKind.ssh,
        'vencrypt' => DeviceKind.linux,
        _ => null,
      };
      Server add(String user) {
        final s = library.add(
          'Work',
          url,
          pin,
          device: kind == null
              ? null
              : DirectDevice(kind, url, username: user, fingerprint: pin),
        );
        if (kind == null) {
          s.hermesUsername = user;
          library.cache();
        }
        return s;
      }

      final first = add('first');
      expect(library.alreadySaved(url, null, 'second'), isFalse);
      final second = add('second');
      expect(library.alreadySaved(url, null, 'first', except: second), isTrue);
      expect(first.key, isNot(second.key));
      if (first.direct) {
        await first.unlockDevice('one', remember: true);
        await second.unlockDevice('two', remember: true);
        await second.unlockDevice('unsaved', remember: false);
      }
      final restored = Library(prefs);
      final cards = restored.servers.where((s) => s.url == url).toList();
      for (final card in cards) {
        await card.restoringPassword;
      }
      expect(cards.map((s) => s.key), [first.key, second.key]);
      expect(cards.map((s) => s.account), ['first', 'second']);
      if (first.ssh) {
        expect(restored.gateway(first.key), same(cards.first));
        expect(restored.gateway(second.key), same(cards.last));
      }
      if (first.direct) {
        expect(cards.first.device!.password, 'one');
        expect(cards.last.locked, isTrue);
      }
    }
  });

  const port = int.fromEnvironment('RDP_LOOPBACK_PORT');
  if (port == 0) return;
  final endpoint = deviceAddress('127.0.0.1:$port', DeviceKind.rdp);

  testWidgets(
    'Add server accepts a second RDP login after verification and rejects the same account',
    (t) async {
      final fingerprint = (await t.runAsync(() => inspectRdp(endpoint)))!;
      final first = library.add(
        'Desk',
        endpoint,
        fingerprint,
        device: DirectDevice(
          DeviceKind.rdp,
          endpoint,
          username: 'dev',
          fingerprint: fingerprint,
        ),
      );
      await first.unlockDevice('first-password', remember: true);
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<Server>(
                  context: context,
                  builder: (_) => Login(library, null),
                ),
                child: const Text('Add server'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pumpAndSettle();
      }

      Finder field(String label) => find.widgetWithText(TextField, label);
      await tap(find.text('Add server'));
      await tap(find.text('Hermes Agent Screens').last);
      await tap(find.text('RDP · Windows / xrdp').last);
      await t.enterText(field('Device IP or hostname'), endpoint.authority);
      await t.enterText(field('Server name (optional)'), 'Desk');
      await t.runAsync(() async {
        await t.tap(find.text('Continue'));
        await Future<void>.delayed(const Duration(milliseconds: 600));
      });
      await t.pumpAndSettle();
      expect(find.text('Username'), findsOneWidget);
      expect(t.widget<TextField>(field('Password')).controller!.text, isEmpty);
      await t.enterText(field('Username'), ' dev ');
      await t.enterText(field('Password'), 'second-password');
      await tap(find.text('Save & connect'));
      expect(
        find.textContaining('This account is already saved'),
        findsOneWidget,
      );
      expect(library.servers, hasLength(1));
      expect(await Server.storage.read(key: first.key), 'first-password');
      await t.enterText(field('Username'), 'qa');
      await t.pumpAndSettle();
      await tap(find.text('Remember password'));
      await tap(find.text('Save & connect'));
      final restored = Library(prefs);
      for (final s in restored.servers) {
        await s.restoringPassword;
      }
      expect(restored.servers.map((s) => s.account), ['dev', 'qa']);
      expect(restored.servers.map((s) => s.device!.password), [
        'first-password',
        'second-password',
      ]);
      expect(restored.servers.map((s) => s.key).toSet(), hasLength(2));
      await t.pumpWidget(Screens(restored));
      await t.pumpAndSettle();
      expect(find.textContaining('RDP · dev ·'), findsOneWidget);
      expect(find.textContaining('RDP · qa ·'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  test('Two saved RDP logins at one address can stream concurrently', () async {
    final fingerprint = await inspectRdp(endpoint);
    final frames = [Completer<void>(), Completer<void>()];
    final sessions = <Session>[];
    for (final user in ['first', 'second']) {
      final s = library.add(
        'Work',
        endpoint,
        fingerprint,
        device: DirectDevice(
          DeviceKind.rdp,
          endpoint,
          username: user,
          fingerprint: fingerprint,
        ),
      );
      await s.unlockDevice('fixture-$user', remember: true);
    }
    for (final card in Library(prefs).servers) {
      await card.restoringPassword;
      final ready = frames[sessions.length];
      final session = Session(
        card.api,
        () => throw StateError('unexpected gateway'),
        Server.desktop,
        (_, w, h) {
          if (!ready.isCompleted && w > 0 && h > 0) ready.complete();
        },
        () {},
        device: card.device,
      );
      addTearDown(session.close);
      sessions.add(session);
      await session.connect();
      expect(session.canSend, isTrue, reason: session.failure);
      await ready.future.timeout(const Duration(seconds: 5));
    }
    expect(sessions.every((s) => s.canSend), isTrue);
    await sessions.first.setControl(false);
    expect(sessions.last.canSend, isTrue);
  });
}
