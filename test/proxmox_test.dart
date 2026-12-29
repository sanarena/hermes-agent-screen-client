import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/library.dart';
import 'package:hermes_screens/peer_signal.dart';
import 'package:hermes_screens/proxmox.dart';
import 'package:hermes_screens/session.dart';
import 'package:shared_preferences/shared_preferences.dart';

const kind = DeviceKind.proxmox;
const account = 'console@pve';
const secret = 'fixture+&=!';
const ticket = 'VNCtest1:PVEVNC:+/=?&%';
const qemuPort = int.fromEnvironment('QEMU_FIXTURE_PORT');

class Fixture {
  late HttpServer host;
  late PeerIdentity identity;
  late Uri uri;
  String node = 'alpha';
  String status = 'running';
  int requests = 0, consoles = 0;
  bool token = false, twoFactor = false, redirect = false, denied = false;
  final input = Completer<void>();
  final frames = <List<int>>[];
  Future<void> start() async {
    identity = await PeerIdentity.create();
    host = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      identity.context,
    );
    uri = deviceAddress('127.0.0.1:${host.port}', kind);
    host.listen(handle, onError: (Object _) {});
  }

  DirectDevice device({String? pin}) => DirectDevice(
    kind,
    uri.replace(path: '/101'),
    username: token ? '$account!robin' : account,
    password: secret,
    fingerprint: pin ?? identity.pin,
  );

  Future<void> handle(HttpRequest req) async {
    requests++;
    final res = req.response;
    Future<void> reply(Object data) async {
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode({'data': data}));
      await res.close();
    }

    final path = req.uri.path;
    if (redirect) {
      res.statusCode = 307;
      res.headers.set('location', '/other');
      await res.close();
      return;
    }
    if (path == '/api2/json/access/ticket') {
      expect(token, isFalse);
      expect(req.method, 'POST');
      expect(Uri.splitQueryString(await utf8.decoder.bind(req).join()), {
        'username': account,
        'password': secret,
      });
      await reply({
        'ticket': 'PVE:fixture+/=',
        'CSRFPreventionToken': 'csrf',
        if (twoFactor) 'NeedTFA': 1,
      });
      return;
    }
    if (token) {
      expect(
        req.headers.value('Authorization'),
        'PVEAPIToken=$account!robin=$secret',
      );
      expect(req.headers.value('Cookie'), isNull);
    } else {
      expect(
        Uri.decodeComponent(req.headers.value('Cookie')!),
        'PVEAuthCookie=PVE:fixture+/=',
      );
    }
    if (path == '/api2/json/cluster/resources') {
      expect(req.uri.queryParameters, {'type': 'vm'});
      await reply([
        {'type': 'lxc', 'vmid': 100, 'node': node},
        {'type': 'qemu', 'vmid': 102, 'node': node, 'status': 'stopped'},
        {'type': 'qemu', 'vmid': 103, 'node': node, 'template': 1},
        {'type': 'qemu', 'vmid': 104, 'node': '../bad'},
        {
          'type': 'qemu',
          'vmid': 101,
          'node': node,
          'name': 'Development',
          'status': status,
        },
      ]);
      return;
    }
    final base = '/api2/json/nodes/$node/qemu/101';
    if (path == '$base/vncproxy') {
      consoles++;
      expect(req.method, 'POST');
      expect(req.headers.value('CSRFPreventionToken'), token ? null : 'csrf');
      expect(await utf8.decoder.bind(req).join(), 'websocket=1');
      if (denied) {
        res.statusCode = 403;
        res.write('internal detail $secret $ticket');
        await res.close();
        return;
      }
      await reply({
        'port': '5900',
        'ticket': ticket,
        if (!token || qemuPort != 0) 'password': 'vm45test',
      });
      return;
    }
    expect(path, '$base/vncwebsocket');
    expect(req.uri.queryParameters, {'port': '5900', 'vncticket': ticket});
    expect(req.headers.value('sec-websocket-protocol'), 'binary');
    final ws = await WebSocketTransformer.upgrade(
      req,
      protocolSelector: (_) => 'binary',
    );
    if (qemuPort != 0) {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        qemuPort,
      );
      socket.listen(ws.add, onDone: ws.close);
      ws.listen((data) {
        record(data);
        socket.add(data);
      }, onDone: socket.destroy);
      return;
    }
    final challenge = Uint8List.fromList(List.generate(16, (i) => i));
    ws.add(ascii.encode('RFB 003.008\n'));
    await for (final bytes in ws) {
      record(bytes);
      if (frames.length == 1) {
        expect(bytes, ascii.encode('RFB 003.008\n'));
        ws.add([1, 2]);
      } else if (frames.length == 2) {
        expect(bytes, [2]);
        ws.add(challenge);
      } else if (frames.length == 3) {
        expect(bytes, vncResponse(token ? 'VNCtest1' : 'vm45test', challenge));
        ws.add([0, 0, 0, 0]);
      } else if (frames.length == 4) {
        expect(bytes, [1]);
        ws.add([0, 2, 0, 1, ...List.filled(20, 0)]);
      } else if (bytes.first == 3 && !sent) {
        sent = true;
        ws.add([
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          2,
          0,
          1,
          0,
          0,
          0,
          0,
          9,
          8,
          7,
          0,
          6,
          5,
          4,
          0,
        ]);
      }
    }
  }

  bool sent = false;
  void record(List<int> data) {
    frames.add(data);
    if (data.length == 6 &&
        data[0] == 5 &&
        data[1] == 1 &&
        !input.isCompleted) {
      input.complete();
    }
  }
}

void main() {
  test('Proxmox endpoints require HTTPS and round trip VMIDs', () {
    expect(deviceAddress('host', kind).toString(), 'proxmox://host:8006');
    expect(deviceAddress('https://host', kind).port, 443);
    expect(deviceAddress('proxmox://[::1]:8006/101', kind).path, '/101');
    for (final input in [
      'http://host',
      'u:p@host',
      'host:0',
      'host:65536',
      'host/a',
      'host?token=bad',
      'host#pve',
      'host:8006/001',
    ]) {
      expect(
        () => deviceAddress(input, kind),
        throwsA(isA<Problem>()),
        reason: input,
      );
    }
  });
  group('Pinned Proxmox API and console', () {
    late Fixture f;
    setUp(() async {
      f = Fixture();
      await f.start();
    });
    tearDown(() async {
      await f.host.close(force: true);
    });
    for (final token in [true, false]) {
      test(
        '${token ? "Token" : "Ticket"} discovery, migration, RFB frame and input',
        () async {
          f.token = token;
          expect(await inspectCertificate(f.uri), f.identity.pin);
          final d = f.device();
          final vms = await Proxmox.discover(d);
          expect(vms.map((v) => v.id), [101, 102]);
          expect(vms.first.address(f.uri), d.address);
          expect(vms.last.running, isFalse);
          f.node = 'beta';
          var received = false;
          final session = Session(
            Hermes(d.address, d.fingerprint, {}, (_) async {}),
            () => throw StateError('Unexpected Hermes RPC'),
            'desktop',
            (bytes, w, h) {
              expect(bytes.length, w * h * 4);
              if (qemuPort == 0) expect(bytes.take(3), [9, 8, 7]);
              received = true;
            },
            () {},
            device: d,
          );
          addTearDown(session.close);
          await session.connect();
          expect(session.canSend, isTrue, reason: session.failure);
          expect(received, isTrue);
          expect(f.consoles, 1);
          session.rfb!.pointer(1, 0, 1);
          await f.input.future.timeout(const Duration(seconds: 3));
          await session.setControl(false);
          expect(session.canSend, isFalse);
          await session.close();
        },
      );
    }
    test(
      'wrong pin sends no credentials, redirects and 2FA fail closed',
      () async {
        await expectLater(
          Proxmox.discover(f.device(pin: '0' * 64)),
          throwsA(isA<Problem>()),
        );
        expect(f.requests, 0);
        f.redirect = true;
        await expectLater(
          Proxmox.discover(f.device()),
          throwsA(isA<Problem>()),
        );
        expect(f.requests, 1);
        f.redirect = false;
        f.twoFactor = true;
        await expectLater(
          Proxmox.discover(f.device()),
          throwsA(
            isA<Problem>().having(
              (e) => e.message,
              'prompt',
              contains('two-factor'),
            ),
          ),
        );
        expect(f.requests, 2);
      },
    );
    test(
      'stopped and denied guests do not leak credentials or start VMs',
      () async {
        f.status = 'stopped';
        await expectLater(
          Proxmox.console(f.device()),
          throwsA(
            isA<Problem>().having(
              (e) => e.message,
              'power state',
              contains('stopped'),
            ),
          ),
        );
        expect(f.consoles, 0);
        f.status = 'running';
        f.denied = true;
        await expectLater(
          Proxmox.console(f.device()),
          throwsA(
            isA<Problem>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('VM.Console'),
                isNot(contains(secret)),
                isNot(contains(ticket)),
              ),
            ),
          ),
        );
      },
    );
    test(
      'VMID and account keep cards, credentials and previews separate',
      () async {
        FlutterSecureStorage.setMockInitialValues({});
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final library = Library(prefs);
        for (final (id, name) in [
          (101, account),
          (102, account),
          (101, 'other@pve'),
        ]) {
          final address = f.uri.replace(path: '/$id');
          expect(library.alreadySaved(address, null, name), isFalse);
          final card = library.add(
            'VM',
            address,
            f.identity.pin,
            device: DirectDevice(
              kind,
              address,
              username: name,
              fingerprint: f.identity.pin,
            ),
          );
          await card.unlockDevice('$secret$id$name', remember: true);
          expect(library.alreadySaved(address, null, name), isTrue);
        }
        expect(prefs.getString('servers'), isNot(contains(secret)));
        final restored = Library(prefs).servers;
        expect(restored.map((s) => s.previewId).toSet().length, 3);
        for (final card in restored) {
          await card.restoringPassword;
          expect(
            card.device!.password,
            '$secret${card.url.pathSegments.single}${card.account}',
          );
        }
      },
    );
  });
}
