import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'hermes.dart';

const relayEndpoint = String.fromEnvironment(
  'HERMES_RELAY',
  defaultValue: 'wss://remote.arminnikdel.com/v1',
);
String _hash(String s) => sha256.convert(utf8.encode(s)).toString();
String normalizeCode(String input) =>
    input.toUpperCase().replaceAll(RegExp(r'[-\s]'), '');
String displayCode(String s) => s
    .replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]}-')
    .replaceAll(RegExp(r'-$'), '');
bool validCode(String s) =>
    RegExp(r'^[A-HJ-NP-Z2-9]{8}$').hasMatch(normalizeCode(s));
String newPairCode() {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final r = Random.secure();
  return List.generate(8, (_) => chars[r.nextInt(chars.length)]).join();
}

String _lookup(String code) => _hash('hermes-code-v1:${normalizeCode(code)}');
final _hex = RegExp(r'^[0-9a-f]{64}$');
String? relayId(Uri u) {
  if (u.scheme != 'rtc' || !u.host.endsWith('.relay.invalid')) return null;
  final id = u.host.split('.').take(2).join();
  return _hex.hasMatch(id) ? id : null;
}

Future<WebSocket> _dial(Map<String, dynamic> message) async {
  final ws = await WebSocket.connect(
    relayEndpoint,
    compression: CompressionOptions.compressionOff,
  ).timeout(const Duration(seconds: 10));
  ws.pingInterval = const Duration(seconds: 17);
  ws.add(jsonEncode(message));
  return ws;
}

class _Pipe {
  final WebSocket ws;
  final StreamIterator<dynamic> messages;
  _Pipe(this.ws) : messages = StreamIterator(ws);
  static Future<(_Pipe, Json)> open(Json query) async {
    final pipe = _Pipe(await _dial(query));
    try {
      if (!await pipe.messages.moveNext().timeout(
        const Duration(seconds: 15),
      )) {
        throw const Problem('The host did not respond.');
      }
      final reply = jsonDecode(pipe.messages.current as String) as Json;
      if (reply.containsKey('error')) {
        throw Problem(switch (reply['error']) {
          'slow' => 'Too many attempts. Wait a minute before trying again.',
          'unknown' =>
            'This code is invalid or expired. Ask the host for a new code.',
          _ => 'The remote host is offline or busy.',
        });
      }
      return (pipe, reply);
    } catch (_) {
      pipe.close();
      rethrow;
    }
  }

  bool _sending = false;
  void close() {
    unawaited(messages.cancel().catchError((_) {}));
    if (!_sending) unawaited(ws.close().catchError((_) => null));
  }

  // The relay accepts at most 128 KiB per binary message. TCP reads can be
  // larger when sending a file. Preserve socket backpressure across frames.
  static Iterable<Uint8List> _frames(Uint8List bytes) sync* {
    const limit = 64 * 1024;
    for (var start = 0; start < bytes.length; start += limit) {
      yield Uint8List.sublistView(
        bytes,
        start,
        min(start + limit, bytes.length),
      );
    }
  }

  Future<void> bridge(Socket socket) async {
    socket.setOption(SocketOption.tcpNoDelay, true);
    Future<void> receive() async {
      while (await messages.moveNext()) {
        socket.add(messages.current as List<int>);
        await socket.flush();
      }
      await socket.close();
    }

    try {
      _sending = true;
      final sending = ws.addStream(socket.expand(_frames)).whenComplete(() {
        _sending = false;
      });
      try {
        await Future.any([receive(), sending]);
      } finally {
        socket.destroy();
        // WebSocket.close throws while addStream still owns the sink.
        await sending;
      }
    } catch (_) {
    } finally {
      socket.destroy();
      close();
    }
  }
}

Future<({Uri address, String pin})> findRemote(String code) async {
  if (!validCode(code)) {
    throw const Problem('Enter the eight characters shown on the host.');
  }
  final (pipe, reply) = await _Pipe.open({
    'op': 'resolve',
    'code': _lookup(code),
  });
  pipe.close();
  final id = reply['id'] as String, pin = reply['pin'] as String;
  if (!_hex.hasMatch(id) || !_hex.hasMatch(pin)) {
    throw const Problem('Invalid relay response.');
  }
  return (
    address: Uri.parse(
      'rtc://${id.substring(0, 32)}.${id.substring(32)}.relay.invalid:5943',
    ),
    pin: pin,
  );
}

// The outer WebSockets carry an inner HTTPS connection, authenticated with
// the same certificate pin as the LAN listener. Never follow a relay URL.
Future<SecureSocket> relaySocket(String id, String pin) async {
  final (pipe, _) = await _Pipe.open({'op': 'open', 'id': id});
  ServerSocket? listener;
  Socket? client;
  try {
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final incoming = listener.first.timeout(const Duration(seconds: 4));
    client = await Socket.connect(listener.address, listener.port);
    final socket = await incoming;
    if (socket.remotePort != client.port) {
      socket.destroy();
      throw const SocketException('Unexpected local connector');
    }
    unawaited(pipe.bridge(socket));
    return await SecureSocket.secure(
      client,
      host: 'localhost',
      context: SecurityContext(withTrustedRoots: false),
      onBadCertificate: (cert) {
        final now = DateTime.now();
        return fingerprint(cert) == pin &&
            now.isAfter(cert.startValidity) &&
            now.isBefore(cert.endValidity);
      },
    ).timeout(const Duration(seconds: 10));
  } catch (_) {
    client?.destroy();
    pipe.close();
    rethrow;
  } finally {
    await listener?.close();
  }
}

class RelayHost {
  RelayHost(
    String key,
    this.pin,
    this.address,
    this.port,
    this.changed,
    this.media,
  ) : _secret = _hash('registration-v1:$key');
  final String _secret, pin;
  final InternetAddress address;
  final int port;
  final void Function() changed;
  final RelayMedia? Function() media;
  WebSocket? _ws;
  final _sockets = <Socket>{};
  bool online = false, closed = false;
  String _code = '';
  void publish(String? code) {
    _code = code == null ? '' : _lookup(code);
    _ws?.add(jsonEncode({'op': 'update', 'code': _code}));
  }

  // Re-register on a new path without rotating the code or tearing down
  // a healthy viewer. A dead Wi-Fi socket can otherwise linger for minutes.
  Completer<void> _path = Completer<void>();
  void networkChanged() {
    if (!_path.isCompleted) _path.complete();
  }

  Future<void> start() async {
    var retry = 1;
    while (!closed) {
      final path = _path = Completer<void>();
      Timer? heartbeat;
      StreamSubscription<dynamic>? registration;
      try {
        final ws = await _dial({
          'op': 'host',
          'secret': _secret,
          'pin': pin,
          'code': _code,
        });
        if (closed) {
          unawaited(ws.close());
          break;
        }
        _ws = ws;
        void refresh() => ws.add(jsonEncode({'op': 'update', 'code': _code}));
        refresh();
        heartbeat = Timer.periodic(
          const Duration(seconds: 28),
          (_) => refresh(),
        );
        final done = Completer<void>();
        void finish() {
          if (!done.isCompleted) done.complete();
        }

        registration = ws.listen(
          (event) {
            if (closed || path.isCompleted) return;
            try {
              final data = jsonDecode(event as String) as Json;
              if (data['op'] == 'status') {
                online = data['ok'] == true;
                retry = 1;
                changed();
              } else if (data['op'] == 'offer') {
                unawaited(_accept(data['ticket'], data['media']));
              }
            } catch (_) {
              finish();
            }
          },
          onError: (Object _) => finish(),
          onDone: finish,
        );
        await Future.any([done.future, path.future]);
      } catch (_) {
      } finally {
        heartbeat?.cancel();
        unawaited(registration?.cancel());
        unawaited(_ws?.close());
        _ws = null;
        online = false;
        if (!closed) changed();
      }
      if (!closed && !path.isCompleted) {
        await Future.any([
          Future<void>.delayed(Duration(seconds: retry)),
          path.future,
        ]);
      }
      retry = path.isCompleted ? 1 : min(20, retry * 2);
    }
  }

  Future<void> _accept(String ticket, String key) async {
    final stream = media();
    if (!_hex.hasMatch(ticket) ||
        closed ||
        key.isNotEmpty &&
            (stream == null || key != stream.key || stream.attached)) {
      return;
    }
    _Pipe? pipe;
    try {
      final (link, _) = await _Pipe.open({
        'op': 'accept',
        'ticket': ticket,
        'secret': _secret,
      });
      pipe = link;
      if (closed) return;
      if (key.isNotEmpty) {
        if (stream == media() && !stream!.attached) await stream._attach(link);
        return;
      }
      final socket = await Socket.connect(
        address,
        port,
        timeout: const Duration(seconds: 4),
      );
      if (closed) {
        socket.destroy();
        return;
      }
      _sockets.add(socket);
      try {
        await link.bridge(socket);
      } finally {
        _sockets.remove(socket);
      }
    } catch (_) {
    } finally {
      pipe?.close();
    }
  }

  void close() {
    closed = true;
    networkChanged();
    unawaited(_ws?.close());
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }
}

// The adapter only talks to this device's own WebRTC engine. The WSS
// connection independently follows the OS network policy (including VPN).
// A tunnel address can be advertised by ICE yet never route back to itself.
int relayRouteRank(
  InternetAddress ip,
  String network,
  InternetAddress? preferred,
) {
  final v6 = ip.type == InternetAddressType.IPv6 ? 1 : 0;
  if (ip.isLoopback) return v6;
  if (RegExp(
    r'^(utun|tun|tap|wg|ppp|ipsec|tailscale|awdl|llw|bridge|veth|docker|vmnet)',
    caseSensitive: false,
  ).hasMatch(network)) {
    return 10 + v6;
  }
  if (ip == preferred) return 2;
  if (RegExp(
    r'^(en|eth|wlan|wl|wi-fi|ethernet)',
    caseSensitive: false,
  ).hasMatch(network)) {
    return 3 + v6;
  }
  return 6 + v6;
}

// WebRTC still negotiates DTLS-SRTP and SCTP between the two devices. A
// single bundled local ICE socket exchanges encrypted datagrams over WSS.
// Only the local WebRTC engine's own candidate can be the UDP destination.
class RelayMedia {
  RelayMedia({this.onDisconnect});
  final void Function()? onDisconnect;
  static final _random = Random.secure();
  final key = _hash('media:${List.generate(32, (_) => _random.nextInt(256))}');
  RawDatagramSocket? _udp;
  final _earlyChecks = <Uint8List>[];
  InternetAddress? _address;
  int? _port;
  _Pipe? _pipe;
  bool _closed = false;
  bool get attached => _pipe != null || _closed;
  // Use only candidates gathered by our own engine. Android may have
  // both cellular and Wi-Fi, and desktop VPNs may omit physical interfaces.
  Future<void> prepare(String localSdp, [InternetAddress? preferred]) async {
    final interfaces = await NetworkInterface.list(includeLoopback: true);
    final all = interfaces.expand((i) => i.addresses).toList();
    final ports = <InternetAddress, int>{};
    for (final c in RegExp(
      r'^a=candidate:\S+ 1 udp \d+ (\S+) (\d+) typ host',
      caseSensitive: false,
      multiLine: true,
    ).allMatches(localSdp)) {
      final ip = InternetAddress.tryParse(c[1]!);
      if (ip == null || ip.isLinkLocal || !all.contains(ip)) continue;
      ports.putIfAbsent(ip, () => int.parse(c[2]!));
    }
    int rank(InternetAddress ip) => relayRouteRank(
      ip,
      interfaces.firstWhere((i) => i.addresses.contains(ip)).name,
      preferred,
    );
    final choices = ports.keys.toList()
      ..sort((a, b) => rank(a).compareTo(rank(b)));
    RawDatagramSocket? bound;
    for (final ip in choices) {
      if (_closed) throw const SocketException('Closed');
      try {
        bound = await RawDatagramSocket.bind(ip, 0);
        break;
      } on SocketException {
        // The interface may have vanished during gathering.
      }
    }
    if (bound == null) {
      throw const Problem('No usable WebRTC network. Check your connection.');
    }
    final udp = bound;
    final addr = udp.address;
    _port = ports[addr]!;
    if (_closed) {
      udp.close();
      throw const SocketException('Closed');
    }
    _udp = udp;
    _address = addr;
    udp.writeEventsEnabled = false;
    udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      for (var d = udp.receive(); d != null; d = udp.receive()) {
        if (d.address.address == addr.address &&
            d.port == _port &&
            d.data.length <= 4096) {
          final link = _pipe;
          if (link != null) {
            link.ws.add(d.data);
          } else if (_earlyChecks.length < 8 && !_closed) {
            // The host can start ICE before the viewer joins the media pipe.
            _earlyChecks.add(d.data);
          }
        }
      }
    }, onError: (_) => close());
  }

  String get candidate =>
      'candidate:1 1 udp 2122260223 ${_address!.address} ${_udp!.port} typ host';

  static String withoutCandidates(String sdp) => sdp
      .split(RegExp(r'\r?\n'))
      .where(
        (l) =>
            !l.startsWith('a=candidate:') &&
            l != 'a=end-of-candidates' &&
            !l.startsWith('a=remote-candidates:'),
      )
      .join('\r\n');

  String remote(String sdp) {
    final rows = withoutCandidates(sdp).split('\r\n');
    final idx = rows.indexWhere((l) => l.startsWith('a=mid:'));
    if (idx < 0) throw const Problem('Invalid media offer.');
    rows.insert(idx + 1, 'a=$candidate');
    return rows.join('\r\n');
  }

  Future<void> join(String id, String secret, void Function() done) async {
    final (link, _) = await _Pipe.open({
      'op': 'open',
      'id': id,
      'media': secret,
    });
    unawaited(_attach(link).whenComplete(done));
  }

  Future<void> _attach(_Pipe pipe) async {
    if (attached) {
      pipe.close();
      return;
    }
    _pipe = pipe;
    try {
      for (final packet in _earlyChecks) {
        pipe.ws.add(packet);
      }
      _earlyChecks.clear();
      while (!_closed && await pipe.messages.moveNext()) {
        final bytes = pipe.messages.current as List<int>;
        if (_port != null && bytes.isNotEmpty && bytes.length <= 4096) {
          _udp?.send(bytes, _address!, _port!);
        }
      }
    } catch (_) {
    } finally {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _earlyChecks.clear();
    _udp?.close();
    _pipe?.close();
    onDisconnect?.call();
  }
}
