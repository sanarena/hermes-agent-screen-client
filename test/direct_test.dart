import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/main.dart';
import 'package:hermes_screens/phone_share.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/session.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('Direct devices use independent endpoints including IPv6 and TLS', () {
    expect(deviceAddress('host.local', DeviceKind.mac).port, 5900);
    expect(deviceAddress('phone.local', DeviceKind.ios).port, 5901);
    expect(deviceAddress('vncs://[::1]:5910', DeviceKind.linux).port, 5910);
    for (final value in [
      'https://test:9120',
      'host:0',
      'vnc://u:p@box',
      'host:70000',
      'host/?test',
      'bad host',
      'host/path',
    ]) {
      expect(
        () => deviceAddress(value, DeviceKind.windows),
        throwsA(isA<Problem>()),
      );
    }
  });

  test(
    'Direct authentication never falls back to unauthenticated access',
    () async {
      for (final version in ['003', '007', '008', '889']) {
        final writes = <List<int>>[];
        final rfb = Rfb(
          Stream.value(
            Uint8List.fromList([
              ...ascii.encode('RFB 003.$version\n'),
              if (version == '003') ...[0, 0, 0, 1] else ...[1, 1],
            ]),
          ),
          writes.add,
          (_, _, _) {},
        );
        await expectLater(rfb.run(password: 'sample'), throwsA(isA<Problem>()));
        expect(writes.length, 1);
      }
    },
  );
  test(
    'Cancelling the iOS picker ends the invitation without a frame',
    () async {
      final events = <String>[];
      var stops = 0;
      var requests = 0;
      final share = PhoneShare(
        start: () async => throw PlatformException(
          code: 'cancelled',
          message: 'Screen sharing cancelled.',
        ),
        nextFrame: () async {
          requests++;
          return null;
        },
        stop: () => stops++,
        status: events.add,
      );
      final port = await share.listen(InternetAddress.loopbackIPv4, port: 0);
      addTearDown(share.close);
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(socket.destroy);
      final client = Rfb(
        socket,
        socket.add,
        (_, _, _) => fail('Unexpected frame'),
      );
      await expectLater(
        client
            .run(password: share.password)
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<Problem>()),
      );
      expect(share.ended, isTrue);
      expect(events.last, 'Screen sharing cancelled.');
      expect(requests, 0);
      expect(stops, 1);
    },
  );
  test('A phone invitation requires approval, streams resized frames and prevents control', () async {
    var started = 0, stopped = 0, requests = 0;
    final share = PhoneShare(
      start: () async {
        started++;
      },
      stop: () {
        stopped++;
      },
      status: (_) {},
      nextFrame: () async {
        requests++;
        return (
          width: requests == 1 ? 160 : 240,
          height: 80,
          jpeg: Uint8List(requests == 1 ? 512 : 18000),
        );
      },
    );
    final port = await share.listen(InternetAddress.loopbackIPv4, port: 0);
    addTearDown(share.close);
    final url = deviceAddress('127.0.0.1:$port', DeviceKind.ios);
    final device = DirectDevice(DeviceKind.ios, url, password: 'wrong');
    final api = Hermes(url, '', {}, (_) async {});
    addTearDown(api.close);
    final frames = <int>[];
    final resized = Completer<void>();
    late Session session;
    session = Session(
      api,
      () async => throw StateError('Reached Hermes'),
      'desktop',
      (_, w, h) {
        frames.add(w);
        if (w == 240 && !resized.isCompleted) resized.complete();
      },
      () {},
      device: device,
    );
    addTearDown(session.close);
    await session.connect();
    expect(session.failure, contains('refused'));
    expect(started, 0);
    device.password = share.password;
    await session.connect();
    expect(session.active, isTrue, reason: session.failure);
    expect(started, 1);
    expect(session.rfb!.jpeg!.length, 512);
    await session.setControl(true);
    session.requestControl();
    expect(session.canSend, isFalse);
    await resized.future.timeout(const Duration(seconds: 3));
    expect(frames.take(2), [160, 240]);
    expect(session.rfb!.jpeg!.length, 18000);
    await session.close();
    share.close();
    expect(stopped, 1);
  });
  testWidgets(
    'Direct devices remain visible with no Hermes servers, no saved plaintext and no polling',
    (t) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      // Keep every protocol card inside the lazily built gallery.
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1600, 1500);
      addTearDown(t.view.reset);
      for (final kind in DeviceKind.values) {
        final url = deviceAddress('${kind.name}.test', kind);
        library.add(
          'My ${kind.label}',
          url,
          '',
          device: DirectDevice(kind, url, password: 'sample'),
        );
      }
      await t.pumpWidget(Screens(library));
      await t.pumpAndSettle();
      expect(find.text('No screens running'), findsNothing);
      expect(find.text('My Mac'), findsOneWidget);
      expect(find.text('My OpenClaw'), findsOneWidget);
      expect(find.text('My Agent Zero'), findsOneWidget);
      expect(find.textContaining('View only'), findsOneWidget);
      expect(prefs.getString('servers'), isNot(contains('sample')));
      expect(
        jsonDecode(prefs.getString('servers')!).length,
        DeviceKind.values.length,
      );
      await t.pump(const Duration(seconds: 26));
      expect(
        library.servers.every((s) => s.error == null && s.running.isEmpty),
        isTrue,
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets('Mac password preference survives restart, edit and opt-out', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final first = Library(prefs);
    final url = deviceAddress('workstation.test', DeviceKind.mac);
    final mac = first.add(
      'Mac',
      url,
      '',
      device: DirectDevice(DeviceKind.mac, url),
    );
    await mac.unlockDevice('testOnly', remember: true);
    expect(mac.remembersPassword, isTrue);
    expect(prefs.getString('servers'), isNot(contains('testOnly')));
    final reopened = Library(prefs);
    final saved = reopened.servers.single;
    await saved.restoringPassword;
    expect(saved.locked, isFalse);
    expect(saved.device!.password, 'testOnly');
    await t.pumpWidget(Screens(reopened));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Device options'));
    await t.pumpAndSettle();
    await t.tap(find.text('Edit connection'));
    await t.pumpAndSettle();
    expect(
      t.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
      isTrue,
    );
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Device options'));
    await t.pumpAndSettle();
    await t.tap(
      find.widgetWithText(
        CheckedPopupMenuItem<String>,
        'Remember VNC password',
      ),
    );
    await t.pumpAndSettle();
    expect(saved.remembersPassword, isFalse);
    expect(saved.locked, isFalse);
    final next = Library(prefs).servers.single;
    await next.restoringPassword;
    expect(next.locked, isTrue);
    expect(next.device!.password, isNull);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('Phone-sized dialog explains the selected host before saving', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 640);
    addTearDown(t.view.reset);
    SharedPreferences.setMockInitialValues({});
    await t.pumpWidget(Screens(Library(await SharedPreferences.getInstance())));
    await t.tap(find.text('Add your first server'));
    await t.pumpAndSettle();
    await t.tap(find.text('Hermes Agent Screens').last);
    await t.pumpAndSettle();
    await t.tap(find.text('VNC · Screen Sharing').last);
    await t.pumpAndSettle();
    await t.tap(find.text('Mac').last);
    await t.pumpAndSettle();
    await t.tap(find.text('Android').last);
    await t.pumpAndSettle();
    expect(find.textContaining('droidVNC-NG'), findsOneWidget);
    expect(find.text('VNC password'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
  });
}
