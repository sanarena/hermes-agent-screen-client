import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/openclaw.dart';

void main() {
  test('A gateway lists available desktops, pairs once and mints a fresh observer per mode', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Json>[];
    final sockets = <WebSocket>[];
    final paths = <String>[];
    addTearDown(() async {
      for (final socket in sockets) {
        await socket.close();
      }
    });
    server.listen((req) async {
      final socket = await WebSocketTransformer.upgrade(req);
      sockets.add(socket);
      if (req.uri.path == '/desktop/observe') {
        paths.add(req.uri.queryParameters['token']!);
        socket.add([1, 2, 3]);
        return;
      }
      socket.add(
        jsonEncode({
          'type': 'event',
          'event': 'connect.challenge',
          'payload': {'nonce': 'sample-${sockets.length}', 'ts': 123456},
        }),
      );
      socket.listen((frame) {
        final call = jsonDecode(frame) as Json;
        final params = call['params'] as Json;
        requests.add(call);
        final payload = switch (call['method']) {
          'connect' => {
            'type': 'hello-ok',
            'protocol': 4,
            'auth': {'deviceToken': 'paired-value'},
          },
          'environments.list' => {
            'environments': [
              {
                'id': 'gateway',
                'label': 'Primary',
                'desktop': true,
                'status': 'available',
              },
              {'id': 'node:dev', 'desktop': true, 'status': 'available'},
              {'id': 'worker:one', 'desktop': true, 'status': 'available'},
              {'id': 'offline', 'desktop': true, 'status': 'offline'},
              {'id': 'no-desktop', 'status': 'available'},
            ],
          },
          'desktop.observe' => {
            'control': params['control'],
            'preauthenticated': true,
            'wsPath': '/desktop/observe?token=sample-${requests.length}',
          },
          _ => throw StateError('Unexpected method'),
        };
        socket.add(
          jsonEncode({
            'type': 'res',
            'id': call['id'],
            'ok': true,
            'payload': payload,
          }),
        );
      });
    });
    final url = deviceAddress('127.0.0.1:${server.port}', DeviceKind.openclaw);
    final device = DirectDevice(
      DeviceKind.openclaw,
      url,
      password: 'initial-value',
    );
    final first = await OpenClaw.open(device, identity: ClawIdentity());
    final targets = await first.desktops();
    expect(targets.map((t) => t.source), [
      {'kind': 'host'},
      {'kind': 'node', 'nodeId': 'dev'},
      {'kind': 'environment', 'environmentId': 'worker:one'},
    ]);
    expect(first.pairing, isNot(contains('initial-value')));
    device.password = first.pairing;
    first.close();
    for (final control in [false, true]) {
      final client = await OpenClaw.open(device);
      try {
        final observer = await client.observe(targets[1].id, control: control);
        expect(await observer.socket.first, [1, 2, 3]);
        expect(observer.password, isNull);
      } finally {
        client.close();
      }
    }
    expect(paths.toSet(), hasLength(2));
    final logins = requests
        .where((c) => c['method'] == 'connect')
        .map((c) => c['params'])
        .toList();
    expect(logins.first['auth'], {'token': 'initial-value'});
    expect(logins.last['auth'], {'deviceToken': 'paired-value'});
    expect(logins.map((p) => p['device']['id']).toSet(), hasLength(1));
    expect(logins.map((p) => p['device']['signature']).toSet(), hasLength(3));
    expect(
      requests
          .where((c) => c['method'] == 'desktop.observe')
          .map((c) => c['params']['control']),
      [false, true],
    );
  });
}
