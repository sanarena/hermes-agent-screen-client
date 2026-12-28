import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'direct.dart';
import 'ssh.dart';
import 'hermes.dart';

const _timeout = Duration(seconds: 9);
String _checkedPin(X509Certificate? cert) {
  final now = DateTime.now();
  if (cert == null ||
      now.isBefore(cert.startValidity) ||
      now.isAfter(cert.endValidity)) {
    throw const Problem('Check the VNC certificate and its validity dates.');
  }
  return fingerprint(cert);
}

Future<String> inspectVeNCrypt(Uri uri) async {
  final socket = await _negotiate(uri, null);
  try {
    return _checkedPin(socket.peerCertificate);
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

// Upgrade the exact pinned endpoint without following redirects or using
// ambient proxy settings. Binary websockify carries a normal RFB stream.
Future<WebSocket> _webSocket(DirectDevice profile) async {
  final uri = profile.address;
  final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = _timeout
    ..badCertificateCallback = (cert, host, port) =>
        host == uri.host &&
        port == uri.port &&
        fingerprint(cert) == profile.fingerprint;
  Future<WebSocket> upgrade() async {
    final random = Random.secure();
    final key = base64.encode(List.generate(16, (_) => random.nextInt(256)));
    final request = await client.getUrl(uri.replace(scheme: 'https'));
    request.followRedirects = false;
    request.headers
      ..set('Connection', 'Upgrade')
      ..set('Upgrade', 'websocket')
      ..set('Sec-WebSocket-Version', '13')
      ..set('Sec-WebSocket-Key', key)
      ..set('Sec-WebSocket-Protocol', 'binary');
    final response = await request.close();
    if (_checkedPin(response.certificate) != profile.fingerprint) {
      throw const Problem('The WebSocket certificate changed.');
    }
    final protocol = response.headers.value('sec-websocket-protocol');
    final expected = base64.encode(
      sha1
          .convert(ascii.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'))
          .bytes,
    );
    if (response.statusCode != 101 ||
        response.headers.value('upgrade')?.toLowerCase() != 'websocket' ||
        response.headers.value('sec-websocket-accept') != expected ||
        (protocol != null && protocol != 'binary')) {
      throw const Problem(
        'Use the binary websockify endpoint, including its path.',
      );
    }
    return WebSocket.fromUpgradedSocket(
      await response.detachSocket(),
      serverSide: false,
      protocol: protocol,
      compression: CompressionOptions.compressionOff,
    );
  }

  try {
    return await upgrade().timeout(_timeout);
  } on HandshakeException {
    throw const Problem('Could not verify the WebSocket server certificate.');
  } finally {
    client.close(force: true);
  }
}

class VncConnection {
  final Stream<dynamic> stream;
  final void Function(List<int>) add;
  final void Function() destroy;
  VncConnection._(this.stream, this.add, this.destroy);

  static Future<VncConnection> open(DirectDevice device) async {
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
    if (uri.scheme == 'wss') {
      final ws = await _webSocket(device);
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
      );
    }
    final Socket socket;
    if (uri.scheme == 'vencrypt') {
      final tls = await _negotiate(uri, device.username);
      try {
        if (_checkedPin(tls.peerCertificate) != device.fingerprint) {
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
