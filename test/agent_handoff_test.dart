import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_screens/agent_zero_control.dart';
import 'package:hermes_screens/direct.dart';
import 'package:hermes_screens/hermes.dart';
import 'package:hermes_screens/session.dart';

class _Channel implements SSHSession {
  final output = StreamController<Uint8List>();
  final commands = <String>[];
  String grant = 'held 0123456789abcdef0123456789abcdef';
  @override
  Stream<Uint8List> get stdout => output.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  void write(Uint8List bytes) {
    final command = utf8.decode(bytes).trim();
    commands.add(command);
    final reply = switch (command) {
      'release' => 'released',
      'ping' => 'pong',
      _ => grant,
    };
    output.add(utf8.encode('$reply\n'));
  }

  @override
  void close() => unawaited(output.close());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host implements SSHClient {
  final channels = <_Channel>[];
  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) async {
    expect(command, r'$HOME/.local/bin/screenrobin-agent-zero --control');
    return channels.removeAt(0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _until(bool Function() check) async {
  for (int i = 0; i < 250; i++) {
    if (check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('No observer transition');
}

void main() {
  test(
    'Agent Zero resumes only its last grant and handles lost control',
    () async {
      final first = _Channel(), second = _Channel(), third = _Channel();
      second.grant = 'changed';
      final host = _Host()..channels.addAll([first, second, third]);
      final lease = AgentZeroControl(host);
      addTearDown(lease.close);
      var lost = 0;
      lease.onLost = () => lost++;
      expect(await lease.take(resume: true), isFalse);
      expect(await lease.take(resume: false), isTrue);
      expect(lease.coordinated, isTrue);
      await lease.release();
      expect(first.commands, ['take', 'release']);
      expect(await lease.take(resume: true), isFalse);
      expect(second.commands, ['resume 0123456789abcdef0123456789abcdef']);
      expect(await lease.take(resume: true), isFalse);
      expect(lost, 0);
      expect(await lease.take(resume: false), isTrue);
      await third.output.close();
      expect(lost, 1);
    },
  );

  test('OpenClaw handoff keeps the Gateway, changes observers and respects eviction', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final modes = <bool>[];
    final observers = <WebSocket>[];
    final gateways = <WebSocket>[];
    addTearDown(() async {
      for (final socket in [...observers, ...gateways]) {
        await socket.close();
      }
      await server.close(force: true);
    });
    final url = deviceAddress('127.0.0.1:${server.port}', DeviceKind.openclaw);
    final device = DirectDevice(
      DeviceKind.openclaw,
      url,
      username: 'gateway',
      password: jsonEncode({
        'deviceToken': 'paired',
        'seed': base64.encode(Uint8List(32)),
      }),
    );
    server.listen((req) async {
      final socket = await WebSocketTransformer.upgrade(req);
      if (req.uri.path == '/desktop/observe') {
        observers.add(socket);
        unawaited(socket.drain<void>());
        socket.add(<int>[
          ...ascii.encode('RFB 003.008\n'),
          1,
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          1,
          ...List.filled(20, 0),
          0,
          0,
          0,
          1,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
          1,
          ...List.filled(8, 0),
        ]);
        return;
      }
      gateways.add(socket);
      socket.add(
        jsonEncode({
          'type': 'event',
          'event': 'connect.challenge',
          'payload': {'nonce': 'sample', 'ts': 123},
        }),
      );
      socket.listen((frame) {
        final call = jsonDecode(frame) as Json;
        final params = call['params'] as Json;
        final Json reply;
        if (call['method'] == 'connect') {
          reply = {
            'type': 'hello-ok',
            'protocol': 4,
            'auth': {'deviceToken': 'paired'},
          };
        } else {
          expect(call['method'], 'desktop.observe');
          modes.add(params['control']);
          reply = {
            'control': modes.last,
            'preauthenticated': true,
            'wsPath': '/desktop/observe?token=sample-${modes.length}',
          };
        }
        socket.add(
          jsonEncode({
            'type': 'res',
            'id': call['id'],
            'ok': true,
            'payload': reply,
          }),
        );
      });
    });
    final s = Session(
      Hermes(url, '', {}, (_) async {}),
      () async => throw StateError('Unexpected Hermes RPC'),
      'desktop',
      (_, w, h) {},
      () {},
      device: device,
    );
    addTearDown(s.close);
    await s.connect(automatic: false);
    expect(s.active, true, reason: s.failure);
    expect(s.canSend, isFalse);
    s.foreground(false);
    s.foreground(true);
    expect(modes, [false]);
    s.requestControl();
    await _until(() => s.canSend);
    expect(s.focus.seconds, 20);
    s.focus.configure(0);
    s.foreground(false);
    await s.focus.giveBack();
    expect(s.canSend, isTrue);
    s.focus.configure(5);
    final releasing = s.focus.giveBack();
    s.foreground(true);
    await releasing;
    await _until(() => s.canSend);
    expect(modes, [false, true, false, true]);
    expect(gateways, hasLength(1));
    s.foreground(false);
    await s.focus.giveBack();
    expect(s.focus.waiting, isTrue);
    s.releaseAll();
    s.foreground(true);
    expect(s.focus.waiting, isFalse);
    expect(s.canSend, isFalse);
    await s.setControl(true);
    expect(s.canSend, isTrue);
    await observers.last.close(4000, 'control-taken:Agent');
    await _until(() => s.active && !s.canSend);
    expect(modes.last, isFalse);
    expect(s.focus.waiting, isFalse);
    expect(gateways, hasLength(2));
  });
}
