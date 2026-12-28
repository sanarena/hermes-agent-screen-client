import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/block/des_base.dart';

import 'hermes.dart';

enum DeviceKind {
  rtc(
    'WebRTC',
    'On the remote desktop, open Hermes Screens → Host this Mac or Host this computer. On a phone, choose the screen sharing option. Compare the fingerprint and enter the pairing code.',
  ),
  ssh(
    'SSH',
    'Open a terminal and transfer files using SFTP. Verify the host key fingerprint with the administrator before signing in.',
  ),
  rdp(
    'Remote Desktop',
    'Enable Remote Desktop on Windows or use xrdp on Linux. Connect over a trusted LAN or VPN. TLS is required.',
  ),
  mac(
    'Mac',
    'On the Mac, open System Settings → General → Sharing → Screen Sharing. Allow VNC viewers to control the screen with a separate VNC password.',
  ),
  windows(
    'Windows',
    'Start a VNC server such as TightVNC on the PC. Set a primary VNC password and allow connections from your VPN. Windows Remote Desktop (RDP) uses a different protocol.',
  ),
  linux(
    'Linux',
    'For an existing X11 display, use TigerVNC x0vncserver with a password file. For a virtual desktop use Xvnc. Choose VNC password authentication.',
  ),
  android(
    'Android',
    'Start droidVNC-NG with a password. Approve screen sharing on the device. To allow remote input, also enable its input service in Accessibility.',
  ),
  ios(
    'iPhone or iPad',
    'On iOS 27 or later, open this app and choose Local iOS broadcast. Enter the address and temporary password shown there. The owner approves the broadcast. Viewing only.',
  );

  const DeviceKind(this.label, this.guide);
  final String label, guide;
  bool get viewOnly => this == ios;
  int get port => this == rtc
      ? 5943
      : this == ssh
      ? 22
      : this == rdp
      ? 3389
      : viewOnly
      ? 5901
      : 5900;
}

Uri deviceAddress(String input, DeviceKind kind) {
  final text = input.trim();
  final rdp = kind == DeviceKind.rdp;
  final ssh = kind == DeviceKind.ssh;
  final scheme = kind == DeviceKind.rtc
      ? 'rtc'
      : ssh
      ? 'ssh'
      : rdp
      ? 'rdp'
      : 'vnc';
  final u = Uri.tryParse(text.contains('://') ? text : '$scheme://$text');
  if (RegExp(r':0*/?$').hasMatch(text) ||
      u == null ||
      (rdp || ssh || kind == DeviceKind.rtc
          ? u.scheme != scheme
          : !['vnc', 'vncs', 'vencrypt', 'wss'].contains(u.scheme)) ||
      u.host.isEmpty ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      (u.scheme != 'wss' && !['', '/'].contains(u.path)) ||
      u.host.contains('%') ||
      (u.hasPort && (u.port < 1 || u.port > 65535))) {
    if (kind == DeviceKind.rtc) {
      throw const Problem('Enter the address shown on the host.');
    }
    if (ssh) {
      throw const Problem('Enter an SSH hostname or IP and optional port.');
    }
    if (text.startsWith('wss:')) {
      throw const Problem(
        'Use a secure WebSocket URL with no embedded credentials, query or fragment.',
      );
    }
    if (rdp) {
      throw const Problem('Enter an RDP hostname or IP and optional port.');
    }
    throw const Problem('Enter a device IP or hostname and optional VNC port.');
  }
  return Uri(
    scheme: u.scheme,
    host: u.host,
    port: u.hasPort
        ? u.port
        : u.scheme == 'wss'
        ? 443
        : kind.port,
    path: u.scheme == 'wss' ? (u.path.isEmpty ? '/websockify' : u.path) : null,
  );
}

// The numeric IDs form part of the native bridge ABI. Saved profiles use names.
enum RdpSignIn {
  automatic(0),
  tlsPassword(1),
  windowsScreen(2);

  const RdpSignIn(this.id);
  final int id;

  static RdpSignIn saved(Object? name) =>
      values.where((v) => v.name == name).firstOrNull ?? automatic;
}

class DirectDevice {
  final DeviceKind kind;
  final Uri address;
  String? password;
  String username;
  final String fingerprint;
  RdpSignIn signIn;
  bool keyAuth;
  final String? via;
  DirectDevice? gateway;
  bool get peer => kind == DeviceKind.rtc;
  bool get ssh => kind == DeviceKind.ssh;
  Map<String, dynamic> gatewayParams() => {
    'address': address.toString(),
    'pin': fingerprint,
    'username': username,
    'keyAuth': keyAuth,
    'secret': password,
  };
  static DirectDevice? readGateway(Map? data) => data == null
      ? null
      : DirectDevice(
          DeviceKind.ssh,
          deviceAddress(data['address'], DeviceKind.ssh),
          fingerprint: data['pin'],
          username: data['username'],
          keyAuth: data['keyAuth'],
          password: data['secret'],
        );
  bool get interactive =>
      kind == DeviceKind.rdp && signIn == RdpSignIn.windowsScreen;
  DirectDevice(
    this.kind,
    this.address, {
    this.password,
    this.keyAuth = false,
    this.via,
    this.gateway,
    this.username = '',
    this.fingerprint = '',
    this.signIn = RdpSignIn.automatic,
  });

  Future<Socket> connect() async {
    if (via != null || !['vnc', 'vncs'].contains(address.scheme)) {
      throw StateError("Use the configured transport");
    }
    if (kind == DeviceKind.rdp) throw StateError('Use the RDP transport');
    if (password == null) throw const Problem('Enter the VNC password.');
    const timeout = Duration(seconds: 7);
    final socket = address.scheme == 'vncs'
        ? await SecureSocket.connect(
            address.host,
            address.port,
            timeout: timeout,
          )
        : await Socket.connect(address.host, address.port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    return socket;
  }
}

// Classic VNC password authentication, using the protocol's per-byte bit
// order. It does not encrypt the transport. Use a private VPN or TLS tunnel.
Uint8List vncResponse(String password, Uint8List challenge) {
  if (password.isEmpty ||
      password.length > 8 ||
      password.codeUnits.any((c) => c < 32 || c > 126)) {
    throw const Problem(
      'Use a VNC password of 1–8 printable ASCII characters.',
    );
  }
  if (challenge.length != 16) throw const FormatException('VNC challenge');
  final key = Uint8List(8);
  final bytes = ascii.encode(password);
  for (var i = 0; i < bytes.length; i++) {
    for (var j = 0; j < 8; j++) {
      key[i] |= ((bytes[i] >> j) & 1) << (7 - j);
    }
  }
  final cipher = DesBase();
  final schedule = cipher.generateWorkingKey(true, key);
  final response = Uint8List(16);
  for (final offset in [0, 8]) {
    cipher.desFunc(schedule, challenge, offset, response, offset);
  }
  return response;
}
