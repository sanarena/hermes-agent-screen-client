import 'dart:async';
import 'dart:typed_data';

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
  if (const String.fromEnvironment('RDP_TEST_LIBRARY').isNotEmpty) {
    test('packaged RDP bridge exports every entry point', () {
      expect(rdpAvailable, isTrue);
    });
  }
  RdpStream surface() => RdpStream(
    DirectDevice(
      DeviceKind.rdp,
      deviceAddress('desktop.example', DeviceKind.rdp),
    ),
    (_, _, _) {},
  );

  test(
    'RDP reuses full frames and patches distant tiles without filling the gap',
    () {
      final stream = surface();
      final base = Uint32List(1024 * 512);
      stream.applyFrame(1024, 512, [(0, 0, 1024, 512)], base);
      expect(identical(base, stream.pixels), isTrue);
      stream.changed.clear();
      stream.applyFrame(1024, 512, [
        (1, 1, 2, 2),
        (1023, 511, 1, 1),
      ], Uint32List.fromList([11, 12, 21, 22, 42]));
      expect(stream.changed, {0, 259});
      expect(stream.pixels.sublist(1024, 1028), [0, 11, 12, 0]);
      expect(stream.pixels.sublist(2048, 2052), [0, 21, 22, 0]);
      expect(stream.pixels.last, 42);
      expect(stream.pixels[1024 * 200 + 555], 0);
    },
  );

  test(
    'RDP resizes on a partial first update and handles full-width bands',
    () {
      final stream = surface();
      stream.applyFrame(600, 400, [(512, 333, 1, 1)], Uint32List.fromList([9]));
      stream.applyFrame(3, 4, [
        (1, 0, 1, 1),
        (0, 1, 3, 2),
      ], Uint32List.fromList([7, 1, 2, 3, 4, 5, 6]));
      expect(stream.changed, {0});
      expect(stream.pixels, [0, 7, 0, 1, 2, 3, 4, 5, 6, 0, 0, 0]);
    },
  );

  test('RDP endpoints cannot be misrouted to VNC or carry secrets', () {
    expect(
      deviceAddress('work.example', DeviceKind.rdp).toString(),
      'rdp://work.example:3389',
    );
    expect(deviceAddress('rdp://[::1]:3391', DeviceKind.rdp).port, 3391);
    for (final raw in [
      '',
      'vnc://host',
      'rdp://user:pass@host',
      'host/path',
      'host:0',
      'host:65536',
      'host?secret',
      'host#fragment',
      'two hosts',
    ]) {
      expect(
        () => deviceAddress(raw, DeviceKind.rdp),
        throwsA(isA<Problem>()),
        reason: raw,
      );
    }
    expect(
      () => deviceAddress('rdp://host', DeviceKind.windows),
      throwsA(isA<Problem>()),
    );
    expect(rdpAccount(r'ACME\person'), ('ACME', 'person'));
    expect(rdpAccount('person@example.com'), ('', 'person@example.com'));
    for (final raw in [' ', r'a\b\c', r'\user', 'x\x00']) {
      expect(() => rdpAccount(raw), throwsA(isA<Problem>()));
    }
  });
  test(
    'RDP input preserves extended keys, mouse releases and both wheel axes',
    () {
      expect(rdpScanCode(0xffe3), 29);
      expect(rdpScanCode(0xff51), 0x14b);
      expect(rdpScanCode(0xffc9), 88);
      expect(rdpScanCode(67), 46);
      expect(rdpScanCode(0x1002603), isNull);
      expect(rdpMouseFlags(0, 4), [0xa000]);
      expect(rdpMouseFlags(4, 0), [0x2000]);
      expect(rdpMouseFlags(1, 1), [0x800]);
      expect(rdpMouseFlags(0, 8), [0x278]);
      expect(rdpMouseFlags(0, 16), [0x388]);
      expect(rdpMouseFlags(0, 32), [0x588]);
      expect(rdpMouseFlags(0, 64), [0x478]);
    },
  );
  test('RDP credentials round-trip without VNC password limits or plaintext in preferences', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final uri = deviceAddress('test.invalid', DeviceKind.rdp);
    final pin = 'a' * 64;
    final server = Library(prefs).add(
      'Desk',
      uri,
      pin,
      device: DirectDevice(
        DeviceKind.rdp,
        uri,
        username: r'test\person',
        fingerprint: pin,
      ),
    );
    await server.unlockDevice('long-🔒-fixture', remember: true);
    expect(prefs.getString('servers'), isNot(contains('long-')));
    final restored = Library(prefs).servers.single;
    await restored.restoringPassword;
    expect(restored.device!.username, r'test\person');
    expect(restored.device!.password, 'long-🔒-fixture');
    expect(restored.device!.fingerprint, pin);
    expect(restored.locked, isFalse);
  });

  test(
    'Existing profiles keep automatic negotiation until explicitly edited',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final uri = deviceAddress('test.invalid', DeviceKind.rdp);
      final server = Library(prefs).add(
        'Desk',
        uri,
        'a' * 64,
        device: DirectDevice(
          DeviceKind.rdp,
          uri,
          username: r'AzureAD\shortname',
          fingerprint: 'a' * 64,
        ),
      );
      await server.unlockDevice('private-value', remember: true);
      expect(RdpSignIn.saved(null), RdpSignIn.automatic);
      expect(RdpSignIn.saved('unknown'), RdpSignIn.automatic);
      await server.configureRdp(
        RdpSignIn.tlsPassword,
        r'AzureAD\shortname',
        '',
        remember: true,
      );
      final restored = Library(prefs).servers.single;
      await restored.restoringPassword;
      expect(restored.device!.signIn, RdpSignIn.tlsPassword);
      expect(restored.device!.password, 'private-value');
      expect(prefs.getString('servers'), isNot(contains('private-value')));
      await expectLater(
        restored.configureRdp(
          RdpSignIn.tlsPassword,
          'another',
          '',
          remember: true,
        ),
        throwsA(isA<Problem>()),
      );
      expect(restored.device!.username, r'AzureAD\shortname');
      await restored.configureRdp(
        RdpSignIn.windowsScreen,
        '',
        '',
        remember: false,
      );
      final screen = Library(prefs).servers.single;
      await screen.restoringPassword;
      expect(screen.locked, false);
      expect(screen.device!.interactive, true);
      expect(screen.remembersPassword, true);
    },
  );

  testWidgets(
    'Edit a saved RDP sign-in without re-entering the same password',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final library = Library(await SharedPreferences.getInstance());
      final uri = deviceAddress('test.invalid', DeviceKind.rdp);
      final server = library.add(
        'Desk',
        uri,
        'a' * 64,
        device: DirectDevice(
          DeviceKind.rdp,
          uri,
          username: r'AzureAD\shortname',
          fingerprint: 'a' * 64,
        ),
      );
      await server.unlockDevice('private-value', remember: true);
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pumpAndSettle();
      }

      Future<void> edit() async {
        await tap(find.byTooltip('Device options'));
        await tap(find.text('Edit connection'));
        expect(find.text('Sign-in method'), findsNothing);
        expect(find.text('Password over TLS'), findsNothing);
        expect(find.text('private-value'), findsNothing);
      }

      Finder field(String label) => find.widgetWithText(TextField, label);
      await edit();
      await t.enterText(field('Server name (optional)'), 'Work PC');
      await tap(find.text('Save'));
      expect(server.label, 'Work PC');
      expect(server.device!.password, 'private-value');
      await edit();
      await t.enterText(field('Username'), r'EXAMPLE\other');
      await tap(find.text('Save'));
      expect(find.text('Enter the account password.'), findsOneWidget);
      expect(server.device!.username, r'AzureAD\shortname');
      await t.enterText(field('Password'), 'new-secret');
      await tap(find.text('Save'));
      final next = Library(library.prefs).servers.single;
      await next.restoringPassword;
      expect(next.device!.username, r'EXAMPLE\other');
      expect(next.device!.password, 'new-secret');
      expect(next.device!.signIn, RdpSignIn.automatic);
      expect(next.label, 'Work PC');
      expect(library.prefs.getString('servers'), isNot(contains('new-secret')));
      await edit();
      await t.enterText(field('Password'), 'not-applied');
      await tap(find.text('Cancel'));
      expect(server.device!.password, 'new-secret');
      await edit();
      await t.enterText(field('Password'), 'updated-password');
      await tap(find.text('Save'));
      final restored = Library(library.prefs).servers.single;
      await restored.restoringPassword;
      expect(restored.device!.password, 'updated-password');
      await t.pumpWidget(const SizedBox());
    },
  );
  // Optional real FreeRDP Sample server on loopback. Supply the test bridge
  // path and fixture port with --dart-define when running this suite.
  const port = int.fromEnvironment('RDP_LOOPBACK_PORT');
  if (port == 0) return;
  final uri = deviceAddress('127.0.0.1:$port', DeviceKind.rdp);
  test(
    'Pinned TLS modes work with a domain logon and an interactive logon',
    () async {
      final pin = await inspectRdp(uri);
      for (final method in RdpSignIn.values) {
        final device = DirectDevice(
          DeviceKind.rdp,
          uri,
          username: r'AzureAD\shortname',
          password: 'test-value',
          fingerprint: pin,
          signIn: method,
        );
        final session = Session(
          Hermes(uri, pin, {}, (_) async {}),
          () => throw StateError('unexpected gateway'),
          'desktop',
          (_, _, _) {},
          () {},
          device: device,
        );
        try {
          await session.connect();
          expect(session.canSend, isTrue, reason: session.failure);
        } finally {
          await session.close();
        }
      }
    },
  );
  test(
    'Live RDP coalesces hidden frames and wakes to present the latest desktop',
    () async {
      final pin = await inspectRdp(uri);
      final device = DirectDevice(
        DeviceKind.rdp,
        uri,
        username: 'demo',
        fingerprint: pin,
      );
      final first = Completer<void>();
      final resumed = Completer<void>();
      var frames = 0;
      final stream = RdpStream(device, (_, _, _) {
        frames++;
        if (!first.isCompleted) {
          first.complete();
        } else if (!resumed.isCompleted) {
          resumed.complete();
        }
      });
      final done = stream.run(password: 'fixture');
      try {
        await first.future.timeout(const Duration(seconds: 5));
        stream.visible = false;
        for (int i = 0; i < 10; i++) {
          stream.pointer(200 + i * 4, 300, 0);
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(frames, 1);
        stream.visible = true;
        await resumed.future.timeout(const Duration(seconds: 4));
      } finally {
        stream.close();
        await done.timeout(const Duration(seconds: 5));
      }
    },
  );

  test('Live RDP rejects a changed certificate and delivers the desktop and input updates', () async {
    final pin = await inspectRdp(uri);
    expect(pin.length, 64);
    final device = DirectDevice(
      DeviceKind.rdp,
      uri,
      username: 'demo',
      password: 'fixture',
      fingerprint: pin,
    );
    final mismatch = DirectDevice(
      DeviceKind.rdp,
      uri,
      username: 'demo',
      fingerprint: '0' * 64,
    );
    await expectLater(
      RdpStream(
        mismatch,
        (_, _, _) => fail('wrong host'),
      ).run(password: 'fixture'),
      throwsA(
        isA<Problem>().having(
          (e) => e.message,
          'error',
          contains('certificate changed'),
        ),
      ),
    );
    final second = Completer<void>();
    int frames = 0;
    final session = Session(
      Hermes(uri, pin, {}, (_) async {}),
      () => throw StateError('unexpected gateway'),
      'desktop',
      (data, w, h) {
        expect(data.length, w * h * 4);
        expect(data[3], 255);
        if (++frames == 2) second.complete();
      },
      () {},
      device: device,
    );
    addTearDown(session.close);
    await session.connect();
    expect(session.canSend, isTrue, reason: session.failure);
    session.rfb!.pointer(510, 465, 0);
    await second.future.timeout(const Duration(seconds: 4));
    await session.setControl(false);
    expect(session.canSend, isFalse);
    await session.setControl(true);
    expect(session.canSend, isTrue);
  });
  testWidgets(
    'Real certificate makes the phone-sized login appear without a VNC password field',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      SharedPreferences.setMockInitialValues({});
      await t.pumpWidget(
        Screens(Library(await SharedPreferences.getInstance())),
      );
      await t.tap(find.text('Add your first server'));
      await t.pumpAndSettle();
      await t.tap(find.text('Hermes Agent Screens').last);
      await t.pumpAndSettle();
      await t.tap(find.text('RDP · Windows / xrdp').last);
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).first, uri.authority);
      await t.runAsync(() async {
        await t.tap(find.text('Continue'));
        await Future<void>.delayed(const Duration(milliseconds: 600));
      });
      await t.pumpAndSettle();
      expect(find.text('Username'), findsOneWidget);
      expect(find.text('Password'), findsOneWidget);
      expect(find.text('VNC password'), findsNothing);
      expect(find.text('Remember password'), findsOneWidget);
      expect(find.text('Sign-in method'), findsNothing);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
    },
  );
}
