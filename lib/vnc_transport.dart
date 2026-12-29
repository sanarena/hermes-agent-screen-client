import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'agent_zero_control.dart';
import 'desktop_socket.dart';
import 'openclaw.dart';
import 'proxmox.dart';
import 'direct.dart';
import 'ssh.dart';
import 'hermes.dart';

const _timeout = Duration(seconds: 9);
Future<String> inspectVeNCrypt(Uri uri) async {
  final socket = await _negotiate(uri, null);
  try {
    return checkedPin(socket.peerCertificate);
  } finally {
    socket.destroy();
  }
}

// RFB 3.8, VeNCrypt 0.2. Only X509Vnc and X509Plain. Do not retry
// without TLS if the requested subtype isn't offered.
Future<SecureSocket> _negotiate(Uri uri, String? username) async {
  final raw = await Socket.connect(uri.host, uri.port, timeout: _timeout);
  raw.setOption(SocketOption.tcpNoDelay, true);
  final input = StreamIterator(raw);
  var offset = 0;
  Uint8List chunk = Uint8List(0);
  Future<Uint8List> read(int count) async {
    final result = Uint8List(count);
    for (var i = 0; i < count; i++) {
      if (offset == chunk.length) {
        if (!await input.moveNext()) {
          throw const Problem('VeNCrypt negotiation ended early.');
        }
        chunk = input.current;
        offset = 0;
      }
      result[i] = chunk[offset++];
    }
    return result;
  }

  Future<int> byte() async => (await read(1)).first;
  Future<SecureSocket> start() async {
    const banner = 'RFB 003.008\n';
    if (ascii.decode(await read(12)) != banner) {
      throw const Problem('VeNCrypt requires RFB 3.8.');
    }
    raw.add(ascii.encode(banner));
    if (!(await read(await byte())).contains(19)) {
      throw const Problem('This server does not offer VeNCrypt.');
    }
    raw.add([19]);
    if (await byte() != 0 || await byte() != 2) {
      throw const Problem('This server must support VeNCrypt 0.2.');
    }
    raw.add([0, 2]);
    if (await byte() != 0) throw const Problem('VeNCrypt negotiation failed.');
    final count = await byte();
    final list = ByteData.sublistView(await read(count * 4));
    final types = {for (var i = 0; i < count; i++) list.getUint32(i * 4)};
    final selected = username == null
        ? (types.contains(261) ? 261 : 262)
        : username.isEmpty
        ? 261
        : 262;
    if (!types.contains(selected)) {
      throw Problem(
        types.contains(261)
            ? 'Leave the username empty to use X509Vnc.'
            : types.contains(262)
            ? 'Enter a username for X509Plain.'
            : 'Enable X509Vnc or X509Plain on this server.',
      );
    }
    raw.add((ByteData(4)..setUint32(0, selected)).buffer.asUint8List());
    if (await byte() != 1 || offset != chunk.length) {
      throw const Problem('The server refused the TLS upgrade.');
    }
    // StreamIterator pauses on each chunk, as required by SecureSocket.secure.
    return SecureSocket.secure(
      raw,
      host: uri.host,
      onBadCertificate: (_) => true,
    );
  }

  try {
    return await start().timeout(_timeout);
  } catch (_) {
    raw.destroy();
    rethrow;
  }
}

class VncConnection {
  final Stream<dynamic> stream;
  final void Function(List<int>) add;
  final void Function() destroy;
  final String? observerPassword;
  final int? Function()? closeCode;
  final AgentZeroControl? agentZero;
  final OpenClaw? claw;
  final Future<void> Function(void Function(String))? earlyClipboard;
  VncConnection._(
    this.stream,
    this.add,
    this.destroy, {
    this.observerPassword,
    this.closeCode,
    this.agentZero,
    this.claw,
    this.earlyClipboard,
  });

  static Future<VncConnection> open(
    DirectDevice device, {
    bool control = false,
    OpenClaw? existingGateway,
  }) async {
    if (device.openclaw) {
      final client = existingGateway ?? await OpenClaw.open(device);
      try {
        final observer = await client.observe(
          device.username,
          control: control,
        );
        final socket = observer.socket;
        unawaited(socket.done.catchError((_) {}));
        return VncConnection._(
          socket.map((packet) {
            if (packet is! List<int>) {
              throw const Problem('Invalid OpenClaw desktop stream.');
            }
            return packet;
          }),
          (data) => socket.add(Uint8List.fromList(data)),
          client.close,
          observerPassword: observer.password,
          closeCode: () => socket.closeCode,
          claw: client,
        );
      } catch (_) {
        client.close();
        rethrow;
      }
    }
    if (device.kind == DeviceKind.agentZero) {
      final client = await connectSsh(device);
      try {
        final session = await client
            .execute(r'$HOME/.local/bin/screenrobin-agent-zero')
            .timeout(_timeout);
        unawaited(session.stderr.drain<void>().catchError((_) {}));
        final control = AgentZeroControl(client);
        final age = Stopwatch()..start();
        bool startedClipboard = false;
        Stream<Uint8List> frames() async* {
          var started = false;
          await for (final bytes in session.stdout) {
            started = true;
            yield bytes;
          }
          if (!started) {
            throw const Problem(
              'Open Desktop in Agent Zero. Check that the ScreenRobin SSH helper and x11vnc are installed.',
            );
          }
        }

        return VncConnection._(
          frames(),
          (bytes) => session.write(Uint8List.fromList(bytes)),
          () {
            control.close();
            session.close();
            client.close();
          },
          agentZero: control,
          earlyClipboard: (receive) async {
            if (startedClipboard || age.elapsed.inSeconds >= 16) return;
            startedClipboard = true;
            // x11vnc defers remote clipboard updates during startup. The
            // optional helper exits when native RFB selection events begin.
            try {
              final channel = await client
                  .execute(
                    r'$HOME/.local/bin/screenrobin-agent-zero --clipboard',
                  )
                  .timeout(_timeout);
              unawaited(channel.stderr.drain<void>().catchError((_) {}));
              final timer = Timer(const Duration(seconds: 19), channel.close);
              try {
                await for (final line
                    in channel.stdout
                        .cast<List<int>>()
                        .transform(utf8.decoder)
                        .transform(const LineSplitter())) {
                  final text = jsonDecode(line);
                  if (text is String &&
                      text.isNotEmpty &&
                      text.length <= 1024 * 1024) {
                    receive(text);
                  }
                }
              } finally {
                timer.cancel();
                channel.close();
              }
            } catch (_) {
              // Older helpers and images without GTK still have normal RFB.
            }
          },
        );
      } catch (_) {
        client.close();
        rethrow;
      }
    }
    if (device.password == null) throw const Problem('Enter the VNC password.');
    final uri = device.address;
    if (device.via != null) {
      final jump = device.gateway;
      if (jump == null || uri.scheme != 'vnc') {
        throw const Problem('Check this desktop’s SSH gateway.');
      }
      final client = await connectSsh(jump);
      try {
        final channel = await client
            .forwardLocal(uri.host, uri.port)
            .timeout(_timeout);
        unawaited(channel.done.catchError((_) {}));
        return VncConnection._(channel.stream, channel.sink.add, client.close);
      } catch (_) {
        client.close();
        throw const Problem('The SSH gateway could not reach the VNC desktop.');
      }
    }
    if (uri.scheme == 'wss' || device.kind == DeviceKind.proxmox) {
      final (ws, password) = device.kind == DeviceKind.proxmox
          ? await Proxmox.console(device)
          : (await desktopSocket(uri, device.fingerprint), null);
      unawaited(ws.done.catchError((_) {}));
      return VncConnection._(
        ws.map((data) {
          if (data is! List<int>) {
            throw const Problem('Binary WebSocket frames are required.');
          }
          return data;
        }),
        (data) => ws.add(Uint8List.fromList(data)),
        () {
          ws.close();
        },
        observerPassword: password,
      );
    }
    final Socket socket;
    if (uri.scheme == 'vencrypt') {
      final tls = await _negotiate(uri, device.username);
      try {
        if (checkedPin(tls.peerCertificate) != device.fingerprint) {
          throw const Problem(
            'The VeNCrypt certificate changed. Verify the server.',
          );
        }
      } catch (_) {
        tls.destroy();
        rethrow;
      }
      socket = tls;
    } else {
      socket = await device.connect();
    }
    unawaited(socket.done.catchError((_) {}));
    return VncConnection._(socket, socket.add, socket.destroy);
  }
}
