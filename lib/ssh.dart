import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:dartssh2/dartssh2.dart';

import 'direct.dart';
import 'hermes.dart';

const _timeout = Duration(seconds: 10);
Future<List<SSHKeyPair>> decodeIdentity(String secret) async {
  try {
    return await Isolate.run(() {
      final data = jsonDecode(secret);
      return SSHKeyPair.fromPem(data['pem'], data['phrase']);
    });
  } catch (_) {
    throw const Problem(
      'Unable to open the SSH private key. Check its format and passphrase.',
    );
  }
}

// Stop at key exchange. The trust dialog runs before any credentials are used.
Future<String> inspectSsh(Uri url) async {
  String? found;
  final client = SSHClient(
    await SSHSocket.connect(url.host, url.port, timeout: _timeout),
    username: '',
    handshakeTimeout: _timeout,
    onVerifyHostKey: (type, bytes) {
      found = utf8.decode(bytes);
      return false;
    },
  );
  unawaited(client.done.catchError((_) {}));
  try {
    await client.authenticated;
  } catch (_) {
    if (found != null) return found!;
  } finally {
    client.close();
  }
  throw const Problem('Could not read the SSH host key. Check the SSH port.');
}

Future<SSHClient> connectSsh(DirectDevice profile) async {
  final secret = profile.password;
  if (!profile.usesSshLogin ||
      profile.via != null ||
      profile.fingerprint.isEmpty ||
      profile.username.isEmpty ||
      secret == null ||
      secret.isEmpty) {
    throw const Problem('Unlock the SSH connection first.');
  }
  final identities = profile.keyAuth ? await decodeIdentity(secret) : null;
  bool changed = false;
  final client = SSHClient(
    await SSHSocket.connect(
      profile.address.host,
      profile.address.port,
      timeout: _timeout,
    ),
    username: profile.username,
    identities: identities,
    onPasswordRequest: profile.keyAuth ? null : () => secret,
    handshakeTimeout: _timeout,
    authTimeout: const Duration(seconds: 20),
    onVerifyHostKey: (type, bytes) {
      changed = utf8.decode(bytes) != profile.fingerprint;
      return !changed;
    },
  );
  unawaited(client.done.catchError((_) {}));
  try {
    await client.authenticated;
    return client;
  } catch (_) {
    client.close();
    if (changed) {
      throw const Problem(
        'SSH host key changed. Verify the host before trusting a new key.',
      );
    }
    throw const Problem(
      'SSH connection failed. Check the account and authentication method.',
    );
  }
}

// Only the selected desktop is reachable via this session's ephemeral port.
class DesktopTunnel {
  final SSHClient _client;
  final SSHPortForward _forward;
  final Uri endpoint;
  DesktopTunnel._(this._client, this._forward, this.endpoint);

  static Future<DesktopTunnel> open(DirectDevice? gateway, Uri target) async {
    if (gateway == null || !{'rdp', 'openclaw+local'}.contains(target.scheme)) {
      throw const Problem('Select a saved SSH gateway for this desktop.');
    }
    final client = await connectSsh(gateway);
    try {
      final port = await client.forwardLocalPort(
        target.host,
        target.port,
        bindHost: '127.0.0.1',
      );
      return DesktopTunnel._(
        client,
        port,
        target.replace(host: '127.0.0.1', port: port.port),
      );
    } catch (_) {
      client.close();
      throw const Problem('Could not open the SSH tunnel.');
    }
  }

  Future<void> close() async {
    try {
      await _forward.close();
    } finally {
      _client.close();
    }
  }
}
