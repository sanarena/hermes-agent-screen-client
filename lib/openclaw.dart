import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pinenacl/ed25519.dart' show SigningKey;

import 'desktop_socket.dart';
import 'direct.dart';
import 'hermes.dart';
import 'ssh.dart';

String _encode(List<int> data) => base64Url.encode(data).replaceAll('=', '');

class ClawIdentity {
  final SigningKey _key;
  ClawIdentity() : _key = SigningKey.generate();
  ClawIdentity.fromSeed(Uint8List seed) : _key = SigningKey.fromSeed(seed);
  String get id => sha256.convert(_key.verifyKey).toString();

  Json connect(Json challenge, String token, {required bool paired}) {
    final nonce = challenge['nonce'], ts = challenge['ts'];
    if (nonce is! String ||
        nonce.isEmpty ||
        nonce.contains('|') ||
        ts is! int ||
        ts < 0) {
      throw const Problem('Invalid OpenClaw Gateway challenge.');
    }
    // Required by desktop.observe, even for Watch.
    const scopes = ['operator.admin'];
    final platform = Platform.operatingSystem;
    final payload = [
      'v3',
      id,
      'gateway-client',
      'ui',
      'operator',
      scopes.join(','),
      ts,
      token,
      nonce,
      platform,
      '',
    ].join('|');
    return {
      'minProtocol': 4,
      'maxProtocol': 4,
      'client': {
        'id': 'gateway-client',
        'displayName': 'ScreenRobin',
        'version': '2.4.0',
        'platform': platform,
        'mode': 'ui',
      },
      'role': 'operator',
      'scopes': scopes,
      'auth': {if (paired) 'deviceToken': token else 'token': token},
      'device': {
        'id': id,
        'publicKey': _encode(_key.verifyKey),
        'signedAt': ts,
        'nonce': nonce,
        'signature': _encode(_key.sign(utf8.encode(payload)).signature),
      },
    };
  }
}

class ClawTarget {
  final String id, label;
  const ClawTarget(this.id, this.label);
  Json get source {
    if (id == 'gateway') return {'kind': 'host'};
    if (id.startsWith('node:') && id.length > 5) {
      return {'kind': 'node', 'nodeId': id.substring(5)};
    }
    return {'kind': 'environment', 'environmentId': id};
  }
}

// Keep the authenticated control socket alive for the lifetime of the observer.
// Never follow a server-supplied absolute URL, persist an observer URL or reuse it.
class OpenClaw {
  final Uri _base;
  final String _pin;
  final DesktopTunnel? _tunnel;
  final WebSocket _rpc;
  final _challenge = Completer<Json>();
  final _pending = <String, Completer<Json>>{};
  int _serial = 0;
  bool _closed = false;
  WebSocket? _stream;
  late final String pairing;
  OpenClaw._(this._base, this._pin, this._tunnel, this._rpc) {
    unawaited(_rpc.done.catchError((_) {}));
    _rpc.pingInterval = const Duration(seconds: 20);
    _rpc.listen(
      _message,
      onError: (Object _) => close(),
      onDone: close,
      cancelOnError: true,
    );
  }

  static Future<OpenClaw> open(
    DirectDevice profile, {
    ClawIdentity? identity,
  }) async {
    final secret = profile.password;
    if (!profile.openclaw || secret == null || secret.trim().isEmpty) {
      throw const Problem('Enter the OpenClaw Gateway token.');
    }
    final paired = identity == null;
    String token = secret.trim();
    if (paired) {
      try {
        final data = jsonDecode(secret);
        identity = ClawIdentity.fromSeed(base64.decode(data['seed']));
        token = data['deviceToken'];
      } catch (_) {
        throw const Problem('Edit this card and pair OpenClaw again.');
      }
    }
    final local = profile.address.scheme == 'openclaw+local';
    if (!local && profile.address.scheme != 'openclaw' ||
        local && !isLoopbackHost(profile.address.host) ||
        profile.via != null && !local) {
      throw const Problem('Check the OpenClaw Gateway address and SSH route.');
    }
    final tunnel = profile.via == null
        ? null
        : await DesktopTunnel.open(profile.gateway, profile.address);
    final endpoint = tunnel?.endpoint ?? profile.address;
    final base = Uri(
      scheme: local ? 'ws' : 'wss',
      host: endpoint.host,
      port: endpoint.port,
      path: '/',
    );
    OpenClaw? client;
    try {
      final socket = await desktopSocket(
        base,
        profile.fingerprint,
        binary: false,
      );
      client = OpenClaw._(base, profile.fingerprint, tunnel, socket);
      final challenge = await client._challenge.future.timeout(
        const Duration(seconds: 10),
      );
      final result = await client._call(
        'connect',
        identity.connect(challenge, token, paired: paired),
      );
      if (result['type'] != 'hello-ok' || result['protocol'] != 4) {
        throw const Problem(
          'Update OpenClaw to a Gateway with protocol 4 and Host Desktop.',
        );
      }
      final auth = result['auth'];
      final deviceToken = auth is Map ? auth['deviceToken'] : null;
      if (!paired && (deviceToken is! String || deviceToken.isEmpty)) {
        throw const Problem(
          'OpenClaw did not issue a device pairing. Check Gateway permissions.',
        );
      }
      client.pairing = jsonEncode({
        'seed': base64.encode(identity._key.seed),
        'deviceToken': deviceToken ?? token,
      });
      return client;
    } catch (_) {
      if (client == null) {
        await tunnel?.close();
      } else {
        client.close();
      }
      rethrow;
    }
  }

  void _message(dynamic raw) {
    try {
      if (raw is! String || raw.length > 8 * 1024 * 1024) return close();
      final data = jsonDecode(raw) as Json;
      if (data['type'] == 'event' &&
          data['event'] == 'connect.challenge' &&
          !_challenge.isCompleted) {
        _challenge.complete(data['payload'] as Json);
      } else if (data['type'] == 'res') {
        final reply = _pending[data['id']];
        if (reply == null || reply.isCompleted) return;
        if (data['ok'] == true && data['payload'] is Json) {
          reply.complete(data['payload'] as Json);
        } else {
          reply.completeError(_failure(data['error']));
        }
      }
    } catch (_) {
      close();
    }
  }

  Problem _failure(dynamic error) {
    final details = error is Map ? error['details'] : null;
    final code = details is Map ? details['code'] : null;
    final message = error is Map
        ? error['message'].toString().toLowerCase()
        : '';
    if (code == 'PAIRING_REQUIRED' || message.contains('pairing required')) {
      final id = details is Map ? details['requestId'] : null;
      final hint = id is String && RegExp(r'^[a-zA-Z0-9-]{1,80}$').hasMatch(id)
          ? ' ($id)'
          : '';
      return Problem(
        'Approve ScreenRobin in OpenClaw Devices$hint, then retry here. Desktop access requires operator.admin.',
      );
    }
    if (code == 'DESKTOP_CREDENTIALS_REQUIRED') {
      return const Problem(
        'Configure the desktop password file in OpenClaw or enable managed Host Desktop.',
      );
    }
    if (message.contains('disabled') || message.contains('unavailable')) {
      return const Problem(
        'Desktop unavailable. Check Host Desktop in OpenClaw Settings → Labs and the desktop service.',
      );
    }
    if (message.contains('scope')) {
      return const Problem(
        'Approve operator.admin access for ScreenRobin in OpenClaw Devices.',
      );
    }
    if (message.contains('protocol') || message.contains('unknown method')) {
      return const Problem(
        'This Gateway needs an OpenClaw update with Host Desktop and protocol 4.',
      );
    }
    if (message.contains('auth') ||
        message.contains('token') ||
        message.contains('pair')) {
      return const Problem(
        'OpenClaw sign-in failed. Check the Gateway token or edit the card to pair again.',
      );
    }
    return const Problem(
      'OpenClaw refused the request. Check device approval and Host Desktop settings.',
    );
  }

  Future<Json> _call(String method, Json params) async {
    if (_closed) throw const Problem('OpenClaw disconnected.');
    final id = (++_serial).toString();
    final pending = _pending[id] = Completer<Json>();
    try {
      _rpc.add(
        jsonEncode({
          'id': id,
          'type': 'req',
          'method': method,
          'params': params,
        }),
      );
      return await pending.future.timeout(
        Duration(seconds: method == 'desktop.observe' ? 45 : 15),
      );
    } finally {
      _pending.remove(id);
    }
  }

  Future<List<ClawTarget>> desktops() async {
    final result = await _call('environments.list', {});
    final list = result['environments'];
    if (list is! List) throw const Problem('Invalid OpenClaw desktop list.');
    final found = <String, ClawTarget>{};
    bool offline = false;
    for (final item in list.whereType<Json>()) {
      if (item['desktop'] != true) continue;
      if (item['status'] != 'available') {
        offline = true;
        continue;
      }
      final id = item['id'], label = item['label'];
      if (id is String && id.isNotEmpty && id.length <= 512) {
        found[id] = ClawTarget(
          id,
          label is String && label.trim().isNotEmpty ? label.trim() : id,
        );
      }
    }
    if (found.isEmpty) {
      throw Problem(
        offline
            ? 'No OpenClaw desktops are online. Start a node or worker, then retry.'
            : 'OpenClaw has no shared desktop. Enable Host Desktop in Settings → Labs or share a paired node.',
      );
    }
    return found.values.toList();
  }

  Future<({WebSocket socket, String? password})> observe(
    String target, {
    required bool control,
  }) async {
    final result = await _call('desktop.observe', {
      'source': ClawTarget(target, '').source,
      'control': control,
    });
    final path = result['wsPath'];
    final uri = path is String ? Uri.tryParse(path) : null;
    if (uri == null ||
        uri.hasScheme ||
        uri.hasAuthority ||
        uri.hasFragment ||
        uri.path != '/desktop/observe' ||
        (uri.queryParameters['token'] ?? '').isEmpty ||
        result['control'] != control) {
      throw const Problem('OpenClaw did not authorize this desktop mode.');
    }
    try {
      final password = result['preauthenticated'] == true
          ? null
          : result['vncPassword'] as String?;
      if (result['auth'] == 'vnc-password' &&
          result['preauthenticated'] != true &&
          (password == null || password.isEmpty)) {
        throw const Problem(
          'Configure the desktop password file in OpenClaw or enable managed Host Desktop.',
        );
      }
      final ws = await desktopSocket(
        _base.replace(path: uri.path, query: uri.query),
        _pin,
        binary: false,
      );
      if (_closed) {
        unawaited(ws.close());
        throw const Problem('OpenClaw disconnected.');
      }
      _stream = ws;
      return (socket: ws, password: password);
    } catch (_) {
      if (!_closed) {
        try {
          await _call('desktop.release', {
            'wsPath': path,
          }).timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      rethrow;
    }
  }

  // A mode change needs a fresh observer, but the paired RPC connection
  // and any SSH tunnel can stay warm for the lifetime of the viewer.
  void stopObserving() {
    unawaited(_stream?.close());
    _stream = null;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    const failure = Problem(
      'OpenClaw disconnected. Check the Gateway address and device approval.',
    );
    if (!_challenge.isCompleted) _challenge.completeError(failure);
    for (final p in _pending.values) {
      if (!p.isCompleted) p.completeError(failure);
    }
    unawaited(_rpc.close());
    stopObserving();
    unawaited(_tunnel?.close());
  }
}
