import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/rfb.dart';
import 'package:hermes_screens/sftp.dart';
import 'package:hermes_screens/ssh.dart';
import 'package:hermes_screens/vnc_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ssh = deviceAddress('jump.example', DeviceKind.ssh);
  final target = deviceAddress('desktop.example', DeviceKind.linux);

  test('SSH, VeNCrypt and binary WebSocket preserve endpoint identity', () {
    expect(ssh.toString(), 'ssh://jump.example:22');
    expect(
      deviceAddress('vencrypt://desk.example', DeviceKind.linux).port,
      5900,
    );
    final web = deviceAddress(
      'wss://desk.example/console/one',
      DeviceKind.linux,
    );
    expect(web.port, 443);
    expect(web.path, '/console/one');
    expect(
      deviceAddress('wss://desk.example:6080', DeviceKind.mac).path,
      '/websockify',
    );
    for (final value in [
      'ws://desk.example',
      'ssh://desk.example',
      'wss://desk.example/path?token=t',
      'wss://user@desk.example',
      'vencrypt://desk.example/path',
      'wss://desk.example/path#fragment',
    ]) {
      expect(
        () => deviceAddress(value, DeviceKind.linux),
        throwsA(isA<Problem>()),
      );
    }
    for (final value in [
      'user@desk.example',
      'vnc://desk.example',
      'jump.example:0',
      'jump.example/shell',
    ]) {
      expect(
        () => deviceAddress(value, DeviceKind.ssh),
        throwsA(isA<Problem>()),
      );
    }
  });

  test(
    'key authentication stays in secure storage and is bound to the account',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final library = Library(prefs);
      final gateway = library.add(
        'Jump',
        ssh,
        'test-pin',
        device: DirectDevice(
          DeviceKind.ssh,
          ssh,
          username: 'demo',
          keyAuth: true,
          fingerprint: 'test-pin',
        ),
      );
      await gateway.unlockDevice('private material', remember: true);
      final desk = library.add(
        'Desktop',
        target,
        '',
        device: DirectDevice(
          DeviceKind.linux,
          target,
          via: gateway.key,
          gateway: gateway.device,
        ),
      );
      final other = Server(
        'Local',
        target,
        '',
        () {},
        device: DirectDevice(DeviceKind.linux, target),
      );
      expect(desk.key, isNot(other.key));
      expect(desk.previewId, isNot(other.previewId));
      expect(library.inUse(gateway), isTrue);
      final saved = prefs.getString('servers')!;
      expect(saved, isNot(contains('private material')));
      final restored = Library(prefs);
      final jump = restored.gateway(restored.servers.last.device!.via)!;
      await jump.restoringPassword;
      expect(jump.device!.password, 'private material');
      expect(jump.device!.keyAuth, isTrue);
      expect(restored.servers.last.device!.gateway, isNull);
      final metadata = jsonDecode(saved);
      metadata[0]['keyAuth'] = false;
      await prefs.setString('servers', jsonEncode(metadata));
      final stale = Library(prefs).servers.first;
      await stale.restoringPassword;
      expect(stale.locked, isTrue);
      expect(stale.device!.password, isNull);
      await gateway.unlockDevice('temporary', remember: false);
      await prefs.setString('servers', saved);
      final forgotten = Library(prefs).servers.first;
      await forgotten.restoringPassword;
      expect(forgotten.locked, isTrue);
    },
  );

  test('missing pins and gateways stop before networking', () async {
    final device = DirectDevice(
      DeviceKind.linux,
      target,
      via: 'missing',
      password: 'sample',
    );
    await expectLater(VncConnection.open(device), throwsA(isA<Problem>()));
    await expectLater(device.connect(), throwsStateError);
    await expectLater(
      DesktopTunnel.open(null, deviceAddress('desk.example', DeviceKind.rdp)),
      throwsA(isA<Problem>()),
    );
    await expectLater(
      connectSsh(
        DirectDevice(DeviceKind.ssh, ssh, username: 'demo', password: 'sample'),
      ),
      throwsA(isA<Problem>()),
    );
  });

  test('SFTP file names cannot traverse or replace a hidden file', () {
    expect(childPath('/', 'text file.txt'), '/text file.txt');
    for (final value in [
      '',
      '..',
      '.config',
      '../another',
      'a/b',
      r'a\b',
      'bad\x00name',
    ]) {
      expect(() => childPath('/folder', value), throwsA(isA<Problem>()));
    }
  });

  test(
    'VeNCrypt does not fall back when only classic VNC is offered',
    () async {
      final host = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(host.close);
      final received = <int>[];
      final done = host.first.then((s) async {
        try {
          s.add(ascii.encode('RFB 003.008\n'));
          await for (final bytes in s) {
            received.addAll(bytes);
            if (received.length == 12) s.add([1, 2]);
          }
        } finally {
          s.destroy();
        }
      });
      final url = deviceAddress(
        'vencrypt://127.0.0.1:${host.port}',
        DeviceKind.linux,
      );
      await expectLater(
        inspectVeNCrypt(url),
        throwsA(
          isA<Problem>().having(
            (p) => p.message,
            'reason',
            contains('does not offer'),
          ),
        ),
      );
      await done;
      expect(received, ascii.encode('RFB 003.008\n'));
    },
  );

  test(
    'X509Plain encodes byte lengths, never repeats a rejected login',
    () async {
      final sent = <List<int>>[];
      final rfb = Rfb(
        Stream.value(Uint8List.fromList([0, 0, 0, 1])),
        sent.add,
        (_, _, _) => fail('Unexpected desktop'),
        vencryptUser: 'münchen',
      );
      await expectLater(
        rfb.run(password: 'páß'),
        throwsA(isA<Problem>().having((e) => e.code, 'code', 401)),
      );
      final user = utf8.encode('münchen'), pw = utf8.encode('páß');
      expect(sent.single, [
        0,
        0,
        0,
        user.length,
        0,
        0,
        0,
        pw.length,
        ...user,
        ...pw,
      ]);
    },
  );
}
