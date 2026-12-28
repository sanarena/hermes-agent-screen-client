import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/block/des_base.dart';

import 'hermes.dart';

enum DeviceKind {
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
    'On iOS 27 or later, open this app and choose Share my screen. Enter the address and temporary password shown there. The owner approves the broadcast. Viewing only.',
  );

  const DeviceKind(this.label, this.guide);
  final String label, guide;
  bool get viewOnly => this == ios;
  int get port => this == rdp
      ? 3389
      : viewOnly
      ? 5901
      : 5900;
}

Uri deviceAddress(String input, DeviceKind kind) {
  final text = input.trim();
  final rdp = kind == DeviceKind.rdp;
  final scheme = rdp ? 'rdp' : 'vnc';
  final u = Uri.tryParse(text.contains('://') ? text : '$scheme://$text');
  if (RegExp(r':0*/?$').hasMatch(text) ||
      u == null ||
      (rdp ? u.scheme != 'rdp' : !['vnc', 'vncs'].contains(u.scheme)) ||
      u.host.isEmpty ||
      u.userInfo.isNotEmpty ||
      u.hasQuery ||
      u.hasFragment ||
      !['', '/'].contains(u.path) ||
      u.host.contains('%') ||
      (u.hasPort && (u.port < 1 || u.port > 65535))) {
    if (rdp) {
      throw const Problem('Enter an RDP hostname or IP and optional port.');
    }
    throw const Problem('Enter a device IP or hostname and optional VNC port.');
  }
  return Uri(
    scheme: u.scheme,
    host: u.host,
    port: u.hasPort ? u.port : kind.port,
  );
}

// The numeric IDs form part of the native bridge ABI. Saved profiles use names.
enum RdpSignIn {
  automatic(0, 'Automatic (prefer NLA)'),
  tlsPassword(1, 'Password over TLS'),
  windowsScreen(2, 'Windows sign-in screen');

  const RdpSignIn(this.id, this.label);
  final int id;
  final String label;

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
  bool get interactive =>
      kind == DeviceKind.rdp && signIn == RdpSignIn.windowsScreen;
  DirectDevice(
    this.kind,
    this.address, {
    this.password,
    this.username = '',
    this.fingerprint = '',
    this.signIn = RdpSignIn.automatic,
  });

  Future<Socket> connect() async {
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
