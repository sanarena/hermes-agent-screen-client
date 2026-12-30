import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart' show CryptoUtils, X509Utils;
import 'package:crypto/crypto.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'hermes.dart';
import 'relay.dart';

const peerPort = 5943;
const maxSignal = 128 * 1024;
const maxPeerFile = 512 * 1024 * 1024;
String peerSecret() {
  final random = Random.secure();
  return base64Url.encode(List.generate(32, (_) => random.nextInt(256)));
}

// Dual-stack listeners can present an IPv4 peer as ::ffff:a.b.c.d.
InternetAddress? localPeerAddress(InternetAddress? ip) {
  if (ip == null || ip.type != InternetAddressType.IPv6) return ip;
  final b = ip.rawAddress;
  if (b[10] == 255 && b[11] == 255 && b.take(10).every((n) => n == 0)) {
    return InternetAddress.fromRawAddress(b.sublist(12));
  }
  return ip;
}

bool privateNetwork(InternetAddress address) {
  final b = address.rawAddress;
  if (address.isLinkLocal) return true;
  if (address.type == InternetAddressType.IPv6) return b[0] & 0xfe == 0xfc;
  return b[0] == 10 ||
      b[0] == 192 && b[1] == 168 ||
      b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
      b[0] == 100 && b[1] >= 64 && b[1] <= 127;
}

class PeerIdentity {
  final String certificate, key;
  PeerIdentity(this.certificate, this.key);
  bool get expired =>
      !X509Utils.x509CertificateFromPem(certificate)
          .tbsCertificate!
          .validity
          .notAfter
          .isAfter(DateTime.now());
  String get pin => sha256
      .convert(
        base64.decode(
          certificate
              .split('\n')
              .where((s) => !s.startsWith('--'))
              .map((s) => s.trim())
              .join(),
        ),
      )
      .toString();
  SecurityContext get context => SecurityContext()
    ..useCertificateChainBytes(utf8.encode(certificate))
    ..usePrivateKeyBytes(utf8.encode(key));
  static Future<PeerIdentity> create() => Isolate.run(() {
    final pair = CryptoUtils.generateEcKeyPair();
    final csr = X509Utils.generateEccCsrPem(
      {'CN': 'ScreenRobin'},
      pair.privateKey as dynamic,
      pair.publicKey as dynamic,
    );
    final cert = X509Utils.generateSelfSignedCertificate(
      pair.privateKey,
      csr,
      730,
      notBefore: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      cA: false,
    );
    return PeerIdentity(
      cert,
      CryptoUtils.encodePrivateEcdsaKeyToPkcs8(pair.privateKey as dynamic),
    );
  });
}

Future<Uint8List> bounded(Stream<List<int>> stream, int limit) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream.timeout(const Duration(seconds: 15))) {
    if (bytes.length + chunk.length > limit) {
      throw const Problem('Transfer exceeds the size limit.');
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

class PeerSignal {
  final Uri url;
  final String pin;
  final HttpClient _client = HttpClient(
    context: SecurityContext(withTrustedRoots: false),
  );
  PeerSignal(this.url, this.pin) {
    if (url.scheme != 'rtc' || pin.isEmpty) {
      throw const Problem('Verify the host fingerprint first.');
    }
    final id = relayId(url);
    if (id != null) {
      _client.connectionFactory = (uri, proxy, port) async {
        final socket = await relaySocket(id, pin);
        return ConnectionTask.fromSocket(Future.value(socket), socket.destroy);
      };
      _client.idleTimeout = const Duration(seconds: 12);
    }
    _client
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 7)
      ..badCertificateCallback = (cert, h, p) =>
          h == url.host &&
          p == url.port &&
          fingerprint(cert) == pin &&
          DateTime.now().isBefore(cert.endValidity) &&
          DateTime.now().isAfter(cert.startValidity);
  }
  Future<HttpClientResponse> post(
    String path, {
    String? token,
    List<int>? data,
    File? file,
    String? name,
    String? type,
    int? subscription,
    int? offset,
    String? transferId,
  }) async {
    final size = await file?.length();
    if (size != null && size > maxPeerFile) {
      throw const Problem('Choose a file up to 512 MiB.');
    }
    final req = await _client.postUrl(url.replace(scheme: 'https', path: path));
    req.followRedirects = false;
    if (token != null) req.headers.set('Authorization', 'Bearer $token');
    if (name != null) {
      req.headers.set('X-Name', base64Url.encode(utf8.encode(name)));
    }
    if (type != null) req.headers.set('X-Kind', type);
    if (transferId != null) req.headers.set('X-Transfer', transferId);
    if (offset != null) req.headers.set('X-Offset', offset);
    if (subscription != null) req.headers.set('X-Subscription', subscription);
    if (file != null) {
      req.contentLength = size!;
      await req.addStream(file.openRead().timeout(const Duration(seconds: 90)));
    } else {
      req.contentLength = data?.length ?? 0;
      if (data != null) req.add(data);
    }
    // Approval, mobile export and the native folder picker can take longer
    // than a network request. Their lifetime is bounded by the active call.
    final interactive = path == '/files/start' || path == '/files/finish';
    final result = await req.close().timeout(
      Duration(seconds: interactive ? 180 : 65),
    );
    if (result.statusCode != 200) {
      await bounded(result, 2048);
      throw Problem(switch (result.statusCode) {
        401 =>
          path == '/pair'
              ? 'Check the pairing code or generate a new one.'
              : 'This pairing is no longer valid. Edit the card to pair again.',
        403 => 'The host did not allow this action.',
        409 => 'The host is busy or the destination already exists.',
        410 => 'The host ended this session.',
        422 => 'Copy text or compatible media on the phone first.',
        429 => 'Generate a new code on the host.',
        503 => 'Screen capture is unavailable. Check the display and capture permission on the host.',
        _ => 'The host could not complete this request.',
      }, result.statusCode);
    }
    return result;
  }

  Future<Json> request(String path, Json message, {String? token}) async {
    final res = await post(
      path,
      token: token,
      data: utf8.encode(jsonEncode(message)),
    );
    return jsonDecode(
      utf8.decode(
        await bounded(res, path == '/files/start' ? 256 * 1024 : maxSignal),
      ),
    ) as Json;
  }

  void close() => _client.close(force: true);
  static Future<String> pair(Uri url, String pin, String code) async =>
      (await enroll(url, pin, code)).token;
  static Future<({String token, bool permanent})> enroll(
    Uri url,
    String pin,
    String code,
  ) async {
    final link = PeerSignal(url, pin);
    try {
      final result = await link.request('/pair', {
        'code': normalizeCode(code),
        'name': Platform.operatingSystem,
      });
      final token = result['token'];
      if (token is! String || token.length != 44) {
        throw const Problem('Invalid pairing response.');
      }
      return (token: token, permanent: result['permanent'] != false);
    } finally {
      link.close();
    }
  }
}

Future<RTCPeerConnection> newPeer() => createPeerConnection({
  'iceServers': [],
  'sdpSemantics': 'unified-plan',
  'bundlePolicy': 'max-bundle',
  'iceTransportPolicy': 'all',
});

// Gather before exchanging SDP. For remote sessions only the paired local
// media adapter supplies the remote candidate.
Future<String> localDescription(
  RTCPeerConnection peer,
  RTCSessionDescription description,
) async {
  final gathered = Completer<void>();
  peer.onIceGatheringState = (state) {
    if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
        !gathered.isCompleted) {
      gathered.complete();
    }
  };
  await peer.setLocalDescription(description);
  await gathered.future.timeout(const Duration(seconds: 3), onTimeout: () {});
  final sdp = (await peer.getLocalDescription())?.sdp;
  if (sdp == null || !sdp.contains('a=candidate:')) {
    throw const Problem('No local WebRTC route. Check the LAN or VPN.', 502);
  }
  return sdp;
}

Future<void> savePeerFile(
  File file,
  Stream<List<int>> stream,
  int length,
  bool Function() active,
) async {
  if (length < 0 || length > maxPeerFile) {
    throw const Problem('File exceeds the size limit.');
  }
  await file.create(exclusive: true);
  try {
    final handle = await file.open(mode: FileMode.write);
    var n = 0;
    try {
      await for (final chunk in stream.timeout(const Duration(seconds: 30))) {
        n += chunk.length;
        if (!active() || n > length) throw const Problem('Transfer stopped.');
        await handle.writeFrom(chunk);
      }
      if (n != length || !active()) {
        throw const Problem('Transfer interrupted.');
      }
    } finally {
      await handle.close();
    }
  } catch (_) {
    await file.delete();
    rethrow;
  }
}
