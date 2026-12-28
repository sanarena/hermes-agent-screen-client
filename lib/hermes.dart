import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

typedef Json = Map<String, dynamic>;

class Problem implements Exception {
  final String message;
  final int? code;
  const Problem(this.message, [this.code]);
  @override
  String toString() => message;
}

String explain(Object error) => switch (error) {
  Problem() => error.message,
  TimeoutException() => 'Hermes took too long to respond.',
  HandshakeException() =>
    'Certificate changed or expired. Verify the server and reconnect.',
  SocketException() =>
    'Connection failed (${error.osError?.message ?? error.message}). Check Local Network permission, Wi-Fi and port.',
  _ => 'Connection interrupted. Try again.',
};

Uri address(String input) {
  final text = input.trim();
  final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !['', '/'].contains(uri.path) ||
      uri.port < 1 ||
      uri.port > 65535 ||
      uri.host.contains('%')) {
    throw const Problem('Enter an HTTPS hostname or IP and optional port.');
  }
  return Uri(
    scheme: 'https',
    host: uri.host,
    port: uri.hasPort || text.endsWith(':443') ? uri.port : 9120,
  );
}

String digest(String s) => sha256.convert(utf8.encode(s)).toString();
String fingerprint(X509Certificate certificate) =>
    sha256.convert(certificate.der).toString();

Future<String> inspectCertificate(Uri url) async {
  final socket = await SecureSocket.connect(
    url.host,
    url.port,
    timeout: const Duration(seconds: 6),
    onBadCertificate: (_) => true,
  );
  try {
    final cert = socket.peerCertificate!;
    final now = DateTime.now();
    if (now.isBefore(cert.startValidity) || now.isAfter(cert.endValidity)) {
      throw const Problem(
        'The server certificate is outside its validity dates.',
      );
    }
    return fingerprint(cert);
  } finally {
    socket.destroy();
  }
}

const maxMedia = 24 * 1024 * 1024;

class Media {
  final String kind;
  final Uint8List bytes;
  const Media(this.kind, this.bytes);
}

class Hermes {
  final Uri url;
  final String pin;
  final Map<String, String> cookies;
  final Future<void> Function(String) save;
  late final HttpClient _client;
  String? plugin;
  bool closed = false;
  bool get signedIn => cookies.isNotEmpty;

  Hermes(this.url, this.pin, this.cookies, this.save) {
    _client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = const Duration(seconds: 7)
      ..badCertificateCallback = (cert, host, port) =>
          host == url.host &&
          port == url.port &&
          fingerprint(cert) == pin &&
          DateTime.now().isBefore(cert.endValidity) &&
          DateTime.now().isAfter(cert.startValidity);
  }
  void close() {
    closed = true;
    _client.close(force: true);
  }

  static const previewPath = '/api/plugins/screen-previews/image';
  Future<Json> preview(String profile, {String? known, bool refresh = false}) =>
      _request(previewPath, {
        'profile': profile,
        'known': ?known,
        'refresh': refresh,
      }, true).timeout(const Duration(seconds: 8));

  Future<Json> request(String path, {Json? body, bool post = false}) =>
      _request(path, body, post).timeout(const Duration(seconds: 18));
  Future<Json> _request(
    String path,
    Json? body,
    bool post, [
    Uint8List? bytes,
    Map<String, String>? headers,
  ]) async {
    final uri = url.resolve(path);
    if (closed || uri.origin != url.origin) {
      throw const Problem('Server disconnected.');
    }
    final req = await _client.openUrl(
      post || body != null ? 'POST' : 'GET',
      uri,
    );
    req.followRedirects = false;
    req.headers.set('Origin', url.origin);
    req.headers.set(
      'Accept',
      path == previewPath || path.endsWith('/copy-any')
          ? '*/*'
          : 'application/json',
    );
    cookies.forEach((name, value) => req.cookies.add(Cookie(name, value)));
    if (bytes != null) {
      req.headers.contentType = ContentType.binary;
      headers!.forEach(req.headers.set);
      req.contentLength = bytes.length;
      req.add(bytes);
    } else if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close();
    final before = jsonEncode(cookies);
    for (final cookie in res.cookies) {
      if (cookie.maxAge == 0 || cookie.value.isEmpty) {
        cookies.remove(cookie.name);
      } else {
        cookies[cookie.name] = cookie.value;
      }
    }
    if (!closed && jsonEncode(cookies) != before) {
      await save(jsonEncode(cookies));
    }
    if (path == previewPath && [200, 204].contains(res.statusCode)) {
      final buffer = BytesBuilder(copy: false);
      await for (final part in res) {
        if (buffer.length + part.length > 262144) {
          throw const Problem('Unexpected preview size.');
        }
        buffer.add(part);
      }
      final bytes = buffer.takeBytes();
      if (res.statusCode == 200 &&
          (bytes.length < 3 || bytes[0] != 255 || bytes[1] != 216)) {
        throw const Problem('Preview unavailable.');
      }
      int field(String name, int fallback) =>
          int.tryParse(res.headers.value('x-preview-$name') ?? '') ?? fallback;
      return {
        'bytes': bytes,
        'id':
            res.headers.value('x-preview-id') ??
            (bytes.isEmpty ? body!['known'] : sha256.convert(bytes).toString()),
        'age': field('age', 0).clamp(0, 120),
        'after': field('after', 12).clamp(2, 40),
      };
    }
    if (path.endsWith('/copy-any') && res.statusCode == 200) {
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in res) {
        if (buffer.length + chunk.length > maxMedia) {
          throw const Problem('Media exceeds 24 MB.');
        }
        buffer.add(chunk);
      }
      return {
        'screen': res.headers.value('x-screen-profile'),
        'kind': res.headers.value('x-screen-type'),
        'bytes': buffer.takeBytes(),
      };
    }
    final data = await utf8.decoder.bind(res).join();
    final status = res.statusCode;
    if (status == 401 || status == 403 || status == 302) {
      throw Problem(
        path == '/auth/password-login'
            ? 'Check your Hermes username and password.'
            : 'Sign in to Hermes again.',
        status,
      );
    }
    if (status == 429) {
      throw const Problem('Too many requests. Wait before trying again.', 429);
    }
    if (status < 200 || status >= 300) {
      if (path.startsWith('/api/plugins/') &&
          [400, 409, 413].contains(status)) {
        final message = jsonDecode(data)['detail'];
        if (message is String) throw Problem(message, status);
      }
      throw Problem('Hermes returned HTTP $status.', status);
    }
    if (data.isEmpty) return {};
    final result = jsonDecode(data);
    if (result is! Json) {
      throw const Problem('Unexpected response from Hermes.');
    }
    return result;
  }

  String? _provider;

  // Fetch only the public sign-in options while the user is still choosing a
  // server. The first request on Apple devices can bring up Local Network consent.
  Future<String> passwordProvider() async {
    if (_provider != null) return _provider!;
    final providers =
        (await request('/api/auth/providers'))['providers'] as List;
    final provider = providers
        .where((p) => p['supports_password'] == true)
        .firstOrNull;
    if (provider == null) {
      throw const Problem('Enable password sign-in on this Hermes Webapp.');
    }
    return _provider = provider['name'] as String;
  }

  Future<void> login(String username, String password) async {
    final provider = await passwordProvider();
    await request(
      '/auth/password-login',
      body: {'provider': provider, 'username': username, 'password': password},
    );
    if (!signedIn) throw const Problem('Hermes did not create a session.');
  }

  Future<WebSocket> socket(String path, Map<String, String> query) async {
    final uri = url.replace(scheme: 'wss', path: path, queryParameters: query);
    final ws = await WebSocket.connect(
      uri.toString(),
      headers: {'Origin': url.origin},
      customClient: _client,
      compression: CompressionOptions.compressionOff,
    ).timeout(const Duration(seconds: 12));
    ws.pingInterval = const Duration(seconds: 16);
    return ws;
  }

  Future<Rpc> gateway() async {
    final ticket = await request(
      '/api/webapp/socket-ticket?socket=gateway',
      post: true,
    );
    return Rpc(await socket('/api/ws', {'ticket': ticket['ticket']}));
  }

  Set<String> waiting = {};
  bool workspaceAvailable = false;
  Future<List<String>?> live() async {
    for (final name in {?plugin, 'agent-screens', 'screen-clipboard'}) {
      try {
        final data = await request('/api/plugins/$name/status');
        final profiles = List<String>.from(data['screens']);
        waiting = Set<String>.from(data['waiting'] ?? []);
        workspaceAvailable = data['workspace'] == 1;
        plugin = name;
        return profiles;
      } on Problem catch (e) {
        if (e.code != 404) rethrow;
      }
    }
    waiting.clear();
    workspaceAvailable = false;
    plugin = null;
    return null;
  }

  Future<Object?> clipboard(
    String profile,
    String display,
    String viewer,
    String? text, {
    Uint8List? media,
    bool rich = false,
  }) async {
    if (plugin == null) await live();
    if (plugin == null) {
      throw const Problem(
        'Install the Agent Screens plugin for text transfer.',
      );
    }
    if (text != null && utf8.encode(text).length > 262144) {
      throw const Problem('Paste up to 256 KB of text at once.');
    }
    if (media != null && plugin != 'agent-screens') {
      throw const Problem('Enable the Agent Screens plugin for media.');
    }
    if (media != null && (media.isEmpty || media.length > maxMedia)) {
      throw const Problem('Choose one media item up to 24 MB.');
    }
    final binary = rich && plugin == 'agent-screens' && text == null;
    final number = display.replaceFirst(':', '');
    final route = text != null
        ? 'paste'
        : binary
        ? 'copy-any'
        : 'copy';
    final result = media != null
        ? await _request(
            '/api/plugins/agent-screens/paste-media',
            null,
            true,
            media,
            {
              'X-Screen-Profile': profile,
              'X-Screen-Viewer': viewer,
              'X-Screen-Display': number,
            },
          ).timeout(const Duration(seconds: 40))
        : await request(
            '/api/plugins/$plugin/$route',
            body: {
              'display': number,
              if (plugin == 'agent-screens') ...{
                'profile': profile,
                'viewer_id': viewer,
              },
              'text': ?text,
            },
          );
    if (result['screen'] != profile) {
      throw const Problem('Screen changed. Reconnect before copying.');
    }
    if (binary && media == null) {
      final bytes = result['bytes'] as Uint8List;
      final kind = result['kind'] as String;
      return kind == 'text' ? utf8.decode(bytes) : Media(kind, bytes);
    }
    return result['text'];
  }
}

class Rpc {
  final WebSocket ws;
  final pending = <int, Completer<Json>>{};
  int _id = 0;
  bool closed = false;
  final events = <Object, void Function(String, Json)>{};
  final losses = <Object, void Function()>{};
  Rpc(this.ws) {
    ws.listen(
      (msg) {
        try {
          final data = jsonDecode(msg as String) as Json;
          if (data['method'] == 'event') {
            final params = data['params'];
            if (params['payload'] is Json) {
              for (final handler in events.values.toList()) {
                handler(params['type'], params['payload']);
              }
            }
          } else {
            final c = pending.remove(data['id']);
            if (c == null) return;
            if (data['error'] != null) {
              c.completeError(
                Problem(
                  data['error']['message'] ?? 'Hermes refused this request.',
                  data['error']['code'] is int
                      ? data['error']['code'] as int
                      : null,
                ),
              );
            } else if (data['result'] is Json) {
              c.complete(data['result']);
            } else {
              c.completeError(const Problem('Unexpected RPC response.'));
            }
          }
        } catch (_) {
          _end();
        }
      },
      onDone: _end,
      onError: (_) => _end(),
      cancelOnError: true,
    );
  }
  Future<Json> call(
    String method,
    String profile, [
    Json extra = const {},
  ]) async {
    if (closed) throw const Problem('Gateway disconnected.');
    final id = ++_id;
    final response = pending[id] = Completer<Json>();
    try {
      ws.add(
        jsonEncode({
          'id': id,
          'jsonrpc': '2.0',
          'method': method,
          'params': {'profile': profile, ...extra},
        }),
      );
      return await response.future.timeout(
        Duration(seconds: method == 'display.start' ? 60 : 18),
      );
    } finally {
      pending.remove(id);
    }
  }

  void _end() {
    if (closed) return;
    closed = true;
    for (final c in pending.values) {
      c.completeError(const Problem('Gateway disconnected.'));
    }
    pending.clear();
    ws.close();
    for (final handler in losses.values.toList()) {
      handler();
    }
    losses.clear();
    events.clear();
  }

  void close() {
    losses.clear();
    _end();
  }
}
