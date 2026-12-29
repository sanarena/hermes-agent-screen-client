import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'direct.dart';
import 'hermes.dart';

const _timeout = Duration(seconds: 9);
String checkedPin(X509Certificate? cert) {
  final now = DateTime.now();
  if (cert == null ||
      now.isBefore(cert.startValidity) ||
      now.isAfter(cert.endValidity)) {
    throw const Problem('Check the server certificate and its validity dates.');
  }
  return fingerprint(cert);
}

HttpClient pinnedDesktopClient(Uri uri, String pin) {
  return HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..findProxy = ((_) => 'DIRECT')
    ..connectionTimeout = _timeout
    ..badCertificateCallback = (cert, host, port) =>
        host == uri.host &&
        port == uri.port &&
        DateTime.now().isAfter(cert.startValidity) &&
        DateTime.now().isBefore(cert.endValidity) &&
        fingerprint(cert) == pin;
}

// Upgrade the exact pinned endpoint without following redirects or using
// ambient proxy settings. Binary websockify carries a normal RFB stream.
Future<WebSocket> desktopSocket(
  Uri uri,
  String pin, {
  bool binary = true,
  Map<String, String> headers = const {},
}) async {
  final secure = uri.scheme == 'wss';
  if (secure ? pin.isEmpty : uri.scheme != 'ws' || !isLoopbackHost(uri.host)) {
    throw const Problem('Use TLS or a loopback connection.');
  }
  final client = pinnedDesktopClient(uri, pin);
  Future<WebSocket> upgrade() async {
    final random = Random.secure();
    final key = base64.encode(List.generate(16, (_) => random.nextInt(256)));
    final request = await client.getUrl(
      uri.replace(scheme: secure ? 'https' : 'http', port: uri.port),
    );
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    request.headers
      ..set('Connection', 'Upgrade')
      ..set('Upgrade', 'websocket')
      ..set('Sec-WebSocket-Version', '13')
      ..set('Sec-WebSocket-Key', key);
    if (binary) request.headers.set('Sec-WebSocket-Protocol', 'binary');
    final response = await request.close();
    if (secure && checkedPin(response.certificate) != pin) {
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
        (protocol != null && (!binary || protocol != 'binary'))) {
      throw Problem(
        binary ? 'Use the binary websockify endpoint, including its path.' : 'OpenClaw could not open this WebSocket. Check the Gateway address.',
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
