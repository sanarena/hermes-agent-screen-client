import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'desktop_socket.dart';
import 'direct.dart';
import 'hermes.dart';

class ProxmoxVm {
  const ProxmoxVm(this.id, this.name, this.node, this.status);
  final int id;
  final String name, node, status;
  bool get running => status == 'running';
  Uri address(Uri host) => host.replace(path: '/$id');
}

// A card stores a cluster endpoint and VMID. The current node, API login
// ticket and single-use console credentials belong only to this request.
class Proxmox {
  Proxmox._(this.device)
    : _client = pinnedDesktopClient(device.address, device.fingerprint);
  final DirectDevice device;
  final HttpClient _client;
  final _auth = <String, String>{};
  String? _csrf;
  static const _timeout = Duration(seconds: 12);
  static const _invalid = Problem(
    'Unexpected reply from Proxmox VE. Check the HTTPS address and port.',
  );

  static Future<List<ProxmoxVm>> discover(DirectDevice device) =>
      _withLogin(device, (api) => api._machines());

  static Future<(WebSocket, String)> console(DirectDevice device) =>
      _withLogin(device, (api) => api._connect());

  static Future<T> _withLogin<T>(
    DirectDevice device,
    Future<T> Function(Proxmox) use,
  ) async {
    if (device.kind != DeviceKind.proxmox ||
        device.address.scheme != 'proxmox' ||
        device.fingerprint.isEmpty) {
      throw const Problem('Verify the Proxmox VE certificate first.');
    }
    final api = Proxmox._(device);
    try {
      await api._login();
      return await use(api);
    } on Problem {
      rethrow;
    } on HandshakeException {
      throw const Problem(
        'The Proxmox certificate changed or expired. Verify it before adding the server again.',
      );
    } on TimeoutException {
      throw const Problem('Proxmox VE took too long to respond.');
    } on SocketException {
      throw const Problem(
        'Could not reach Proxmox VE. Check the address and network.',
      );
    } catch (_) {
      // Exceptions from an HTTP upgrade can contain the single-use ticket.
      throw _invalid;
    } finally {
      api._client.close(force: true);
    }
  }

  Uri _url(String path, [Map<String, String>? query]) => device.address.replace(
    scheme: 'https',
    port: device.address.port,
    path: '/api2/json/$path',
    queryParameters: query,
  );

  Future<dynamic> _request(
    String path, {
    Map<String, String>? form,
    Map<String, String>? query,
  }) async {
    Future<dynamic> send() async {
      final req = await _client.openUrl(
        form == null ? 'GET' : 'POST',
        _url(path, query),
      );
      req.followRedirects = false;
      _auth.forEach(req.headers.set);
      if (form != null) {
        if (_csrf != null) req.headers.set('CSRFPreventionToken', _csrf!);
        req.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        );
        req.add(utf8.encode(Uri(queryParameters: form).query));
      }
      final response = await req.close();
      if (checkedPin(response.certificate) != device.fingerprint) {
        throw const Problem('Proxmox VE certificate mismatch.');
      }
      switch (response.statusCode) {
        case 200:
          break;
        case 401:
          throw const Problem(
            'Proxmox sign-in failed. Check your realm and password or API token.',
            401,
          );
        case 403:
          throw const Problem(
            'Access denied. Check VM.Audit and VM.Console for this user and token.',
            403,
          );
        default:
          throw Problem(
            'Proxmox VE request failed (HTTP ${response.statusCode}). Check the node and VM status.',
          );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > 8 * 1024 * 1024) throw _invalid;
        bytes.add(chunk);
      }
      final result = jsonDecode(utf8.decode(bytes.takeBytes()));
      if (result is! Json || result['data'] == null) throw _invalid;
      return result['data'];
    }

    return send().timeout(_timeout);
  }

  Future<void> _login() async {
    final account = device.username, secret = device.password;
    if (!RegExp(r'^[^@!\s:=/]+@[a-zA-Z0-9._-]+(![a-zA-Z0-9._-]+)?$')
        .hasMatch(account)) {
      throw const Problem('Enter user@realm or user@realm!token-name.');
    }
    if (secret == null || secret.isEmpty) {
      throw const Problem('Enter the Proxmox password or API token secret.');
    }
    if (account.contains('!')) {
      if (!RegExp(r'^[!-~]+$').hasMatch(secret) ||
          !RegExp(r'^[!-~]+$').hasMatch(account)) {
        throw const Problem('Check the API token ID and secret.');
      }
      _auth['Authorization'] = 'PVEAPIToken=$account=$secret';
      return;
    }
    final data = await _request(
      'access/ticket',
      form: {'username': account, 'password': secret},
    );
    if (data is! Json) throw _invalid;
    if (data['NeedTFA'] == true || data['NeedTFA'] == 1) {
      throw const Problem(
        'This account requires two-factor authentication. Use a scoped Proxmox API token.',
      );
    }
    final ticket = data['ticket'], csrf = data['CSRFPreventionToken'];
    if (ticket is! String ||
        !ticket.startsWith('PVE:') ||
        csrf is! String ||
        csrf.isEmpty) {
      throw _invalid;
    }
    _auth['Cookie'] = 'PVEAuthCookie=${Uri.encodeComponent(ticket)}';
    _csrf = csrf;
  }

  Future<List<ProxmoxVm>> _machines() async {
    final data = await _request('cluster/resources', query: {'type': 'vm'});
    if (data is! List) throw _invalid;
    final machines = <ProxmoxVm>[];
    for (final entry in data.whereType<Json>()) {
      if (entry['type'] != 'qemu' ||
          entry['template'] == 1 ||
          entry['template'] == true) {
        continue;
      }
      final id = int.tryParse('${entry['vmid']}');
      final node = entry['node'];
      if (id == null ||
          id < 100 ||
          id > 999999999 ||
          node is! String ||
          !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]*$').hasMatch(node)) {
        continue;
      }
      final name = entry['name'];
      machines.add(
        ProxmoxVm(
          id,
          name is String && name.isNotEmpty ? name : 'VM $id',
          node,
          entry['status'] ?? 'unknown',
        ),
      );
    }
    machines.sort(
      (a, b) => a.running == b.running
          ? a.id.compareTo(b.id)
          : a.running
          ? -1
          : 1,
    );
    return machines;
  }

  Future<(WebSocket, String)> _connect() async {
    if (device.address.pathSegments.length != 1) {
      throw const Problem(
        'Add a Proxmox VE connection and select a virtual machine.',
      );
    }
    final id = int.tryParse(device.address.pathSegments.single);
    final vm = (await _machines()).where((vm) => vm.id == id).firstOrNull;
    if (vm == null) {
      throw Problem(
        'VM $id was not found. Check the VM ID and VM.Audit permission.',
      );
    }
    if (!vm.running) {
      throw Problem(
        'VM $id is ${vm.status}. Start it in Proxmox VE before connecting.',
      );
    }
    final base = 'nodes/${vm.node}/qemu/$id';
    final data = await _request('$base/vncproxy', form: {'websocket': '1'});
    if (data is! Json) throw _invalid;
    final port = int.tryParse('${data['port']}'), ticket = data['ticket'];
    if (ticket is! String ||
        ticket.length < 8 ||
        ticket.length > 16384 ||
        port == null ||
        port < 1 ||
        port > 65535) {
      throw _invalid;
    }
    // Older PVE versions prefix the ticket with the eight-byte VNC password.
    final password = data['password'] ?? ticket.substring(0, 8);
    if (password is! String || !RegExp(r'^[ -~]{1,8}$').hasMatch(password)) {
      throw _invalid;
    }
    final uri = _url('$base/vncwebsocket', {
      'port': '$port',
      'vncticket': ticket,
    }).replace(scheme: 'wss', port: device.address.port);
    try {
      final ws = await desktopSocket(uri, device.fingerprint, headers: _auth);
      return (ws, password);
    } on Problem {
      throw const Problem(
        'Proxmox could not open the console. Check VM.Console and WebSocket support on the HTTPS endpoint.',
      );
    }
  }
}
