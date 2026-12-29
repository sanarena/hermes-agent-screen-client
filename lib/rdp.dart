import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'direct.dart';
import 'hermes.dart';
import 'rfb.dart';

// Apple links the bridge into the app. Other platforms bundle a private
// library alongside the executable or in Android's native library directory.
DynamicLibrary _loadRdp() {
  const override = String.fromEnvironment('RDP_TEST_LIBRARY');
  if (override.isNotEmpty) return DynamicLibrary.open(override);
  if (Platform.isAndroid) return DynamicLibrary.open('libscreenrobin_rdp.so');
  if (Platform.isWindows || Platform.isLinux) {
    final path = File(Platform.resolvedExecutable).parent.uri
        .resolve(
          Platform.isWindows
              ? 'screenrobin_rdp.dll'
              : 'lib/libscreenrobin_rdp.so',
        )
        .toFilePath();
    if (File(path).existsSync()) return DynamicLibrary.open(path);
  }
  return DynamicLibrary.process();
}

final _lib = _loadRdp();
bool get rdpAvailable {
  try {
    return const [
      'hs_open',
      'hs_close',
      'hs_error',
      'hs_poll',
      'hs_wake_new',
      'hs_wake_set',
      'hs_wake_free',
      'hs_input',
      'hs_paste',
    ].every(_lib.providesSymbol);
  } on ArgumentError {
    return false;
  }
}

typedef _Text = Pointer<Utf8>;
typedef _Handle = Pointer<Void>;
final _open = _lib
    .lookupFunction<
      _Handle Function(_Text, Int32, _Text, _Text, _Text, _Text, Int32),
      _Handle Function(_Text, int, _Text, _Text, _Text, _Text, int)
    >('hs_open');
final _error = _lib
    .lookupFunction<_Text Function(_Handle), _Text Function(_Handle)>(
      'hs_error',
    );
final _close = _lib
    .lookupFunction<Void Function(_Handle), void Function(_Handle)>('hs_close');
final _wakeNew = _lib.lookupFunction<_Handle Function(), _Handle Function()>(
  'hs_wake_new',
);
final _wakeSet = _lib
    .lookupFunction<Void Function(_Handle), void Function(_Handle)>(
      'hs_wake_set',
    );
final _wakeFree = _lib
    .lookupFunction<Void Function(_Handle), void Function(_Handle)>(
      'hs_wake_free',
    );
final _poll = _lib
    .lookupFunction<
      Int32 Function(
        _Handle,
        Int32,
        Int32,
        Pointer<Int32>,
        Pointer<Pointer<Uint8>>,
        _Handle,
      ),
      int Function(
        _Handle,
        int,
        int,
        Pointer<Int32>,
        Pointer<Pointer<Uint8>>,
        _Handle,
      )
    >('hs_poll');
final _input = _lib
    .lookupFunction<
      Int32 Function(_Handle, Int32, Int32, Int32, Int32),
      int Function(_Handle, int, int, int, int)
    >('hs_input');
final _paste = _lib
    .lookupFunction<
      Int32 Function(_Handle, Pointer<Utf16>, Int32),
      int Function(_Handle, Pointer<Utf16>, int)
    >('hs_paste');

(String, String) rdpAccount(String value) {
  final parts = value.trim().split('\\');
  if (parts.length > 2 ||
      parts.any((p) => p.isEmpty || p.contains(RegExp(r'[\x00-\x1f]')))) {
    throw const Problem(r'Enter a username or DOMAIN\username.');
  }
  return (parts.length == 2 ? parts.first : '', parts.last);
}

_Handle _start(
  Uri uri,
  String account,
  String password,
  String pin,
  RdpSignIn method,
) => using((arena) {
  final (domain, user) = method == RdpSignIn.windowsScreen
      ? ('', '')
      : rdpAccount(account);
  _Text utf(String v) => v.toNativeUtf8(allocator: arena);
  final secret = utf(password);
  try {
    return _open(
      utf(uri.host),
      uri.port,
      utf(user),
      utf(domain),
      secret,
      utf(pin),
      method.id,
    );
  } finally {
    final n = secret.length;
    secret.cast<Uint8>().asTypedList(n).fillRange(0, n, 0);
  }
});

// Probe without sending the user's credentials. The native verification
// callback always rejects an empty pin before authentication can start.
Future<String> inspectRdp(Uri uri) => Isolate.run(() {
  if (!rdpAvailable) throw const Problem('RDP is unavailable in this build.');
  final handle = _start(uri, 'guest', '', '', RdpSignIn.automatic);
  try {
    final result = _error(handle);
    final value = result == nullptr ? '' : result.toDartString();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(value)) {
      throw const Problem(
        'Cannot verify this RDP server. Check the address, port and TLS support.',
      );
    }
    return value;
  } finally {
    _close(handle);
  }
});

const _special = <int, int>{
  0xff08: 14,
  0xff09: 15,
  0xff0d: 28,
  0xff8d: 0x11c,
  0xff1b: 1,
  0xffff: 0x153,
  0xff50: 0x147,
  0xff51: 0x14b,
  0xff52: 0x148,
  0xff53: 0x14d,
  0xff54: 0x150,
  0xff55: 0x149,
  0xff56: 0x151,
  0xff57: 0x14f,
  0xff63: 0x152,
  0xffe1: 42,
  0xffe2: 54,
  0xffe3: 29,
  0xffe4: 0x11d,
  0xffe5: 58,
  0xffe9: 56,
  0xffea: 0x138,
  0xffeb: 0x15b,
  0xffec: 0x15c,
  0xffc8: 87,
  0xffc9: 88,
  0xff61: 0x137,
  0xff67: 0x15d,
  0xff7f: 69,
};
int? rdpScanCode(int code) {
  if (code >= 0xffbe && code <= 0xffc7) return 59 + code - 0xffbe;
  if (code > 127) return _special[code];
  final ch = String.fromCharCode(code).toLowerCase();
  for (final (start, row) in const [
    (2, '1234567890-='),
    (16, 'qwertyuiop[]'),
    (30, "asdfghjkl;'`"),
    (43, r'\zxcvbnm,./'),
    (57, ' '),
  ]) {
    final i = row.indexOf(ch);
    if (i >= 0) return start + i;
  }
  return null;
}

List<int> rdpMouseFlags(int previous, int buttons) {
  final out = <int>[];
  for (final (bit, flag) in const [(1, 0x1000), (2, 0x4000), (4, 0x2000)]) {
    if ((previous ^ buttons) & bit != 0) {
      out.add(flag | (buttons & bit != 0 ? 0x8000 : 0));
    }
  }
  for (final (bit, flag) in const [
    (8, 0x278),
    (16, 0x388),
    (32, 0x588),
    (64, 0x478),
  ]) {
    if (buttons & bit != 0) out.add(flag);
  }
  if (out.isEmpty) out.add(0x800);
  return out;
}

typedef _Config = ({
  Uri uri,
  String account,
  String password,
  String pin,
  RdpSignIn signIn,
  SendPort results,
  int wake,
});
Future<void> _worker(_Config config) async {
  final port = config.results;
  final commands = ReceivePort();
  port.send(commands.sendPort);
  final wake = Pointer<Void>.fromAddress(config.wake);
  // Four header fields followed by at most MAX_AREAS rectangles in client.c.
  final meta = calloc<Int32>(4 + 8 * 4);
  final buf = calloc<Pointer<Uint8>>();
  _Handle h = nullptr;
  try {
    h = _start(
      config.uri,
      config.account,
      config.password,
      config.pin,
      config.signIn,
    );
    final err = _error(h);
    if (err != nullptr) {
      port.send(err.toDartString());
      return;
    }
    var stop = false, visible = true, pending = false, rate = 60;
    final clock = Stopwatch()..start();
    int next = 0;
    commands.listen((event) {
      if (event == null) {
        stop = true;
        return;
      }
      if (event is bool) {
        if (event && !visible) next = 0;
        visible = event;
        return;
      }
      if (event is int) {
        rate = event;
        pending = false;
        return;
      }
      if (event is String) {
        final text = event.toNativeUtf16();
        try {
          port.send((_paste(h, text, (event.length + 1) * 2) != 0,));
        } finally {
          malloc.free(text);
        }
        return;
      }
      for (final (int op, int a, int b, int c)
          in event as List<(int, int, int, int)>) {
        if (_input(h, op, a, b, c) == 0) {
          stop = true;
          break;
        }
      }
    });
    // Service network and input independently of frame pacing. At most one
    // patch may be in transit. GDI coalesces changes while the UI is busy.
    while (!stop) {
      final now = clock.elapsedMicroseconds;
      final ready = !pending && (visible || next == 0);
      final remaining = next - now;
      // Input, visibility and UI acknowledgements wake this wait immediately.
      // Only a rate-limited frame needs a shorter deadline.
      final wait = ready && remaining > 0 ? (remaining + 999) ~/ 1000 : 80;
      final code = _poll(
        h,
        wait,
        ready && remaining <= 0 ? 1 : 0,
        meta,
        buf,
        wake,
      );
      if (code < 0) break;
      if (code == 1) {
        final w = meta[0], height = meta[1], stride = meta[2], count = meta[3];
        final raw = buf.value.asTypedList(stride * height);
        final regions = <(int, int, int, int)>[];
        final rows = <Uint8List>[];
        for (int i = 4; i < 4 + count * 4; i += 4) {
          final x = meta[i],
              y = meta[i + 1],
              rw = meta[i + 2],
              rh = meta[i + 3];
          regions.add((x, y, rw, rh));
          final start = y * stride + x * 4;
          if (stride == rw * 4) {
            rows.add(Uint8List.sublistView(raw, start, start + stride * rh));
          } else {
            for (int j = 0; j < rh; j++) {
              final offset = start + j * stride;
              rows.add(Uint8List.sublistView(raw, offset, offset + rw * 4));
            }
          }
        }
        pending = true;
        final period = 1000000 ~/ rate;
        final sent = clock.elapsedMicroseconds;
        next = (next == 0 || sent - next >= period ? sent : next) + period;
        // Snapshot borrowed GDI memory once. Transfer ownership across the
        // isolate boundary instead of copying a second full desktop.
        port.send((w, height, regions, TransferableTypedData.fromList(rows)));
      } else if (code == 2) {
        final pixels = Uint8List.fromList(
          buf.value.asTypedList(meta[0] * meta[1] * 4),
        );
        for (int i = 0; i < pixels.length; i += 4) {
          final alpha = pixels[i + 3];
          if (alpha < 255) {
            for (int k = i; k < i + 3; k++) {
              pixels[k] = pixels[k] * alpha ~/ 255;
            }
          }
        }
        port.send(CursorShape(meta[0], meta[1], meta[2], meta[3], pixels));
      } else if (code == 3) {
        port.send(CursorShape(0, 0, 0, 0, Uint8List(0)));
      } else if (code == 4) {
        port.send(true);
      } else if (code == 5) {
        final units = buf.value.cast<Uint16>().asTypedList(meta[0] ~/ 2);
        port.send((String.fromCharCodes(units.takeWhile((c) => c != 0)),));
      }
      await Future<void>.delayed(Duration.zero);
    }
  } catch (_) {
    port.send('Remote Desktop failed to start.');
  } finally {
    commands.close();
    _close(h);
    calloc.free(meta);
    calloc.free(buf);
  }
}

class RdpStream extends DesktopStream {
  final DirectDevice device;
  final Uri? endpoint;
  RdpStream(this.device, super.frame, {this.endpoint});
  SendPort? _commands;
  _Handle _wake = nullptr;
  void _post(Object? command) {
    final commands = _commands;
    if (commands == null) return;
    commands.send(command);
    if (_wake != nullptr) _wakeSet(_wake);
  }

  bool _closed = false, _visible = true;
  int _buttons = 0;
  Completer<void>? _pasteAck;
  final _stopped = Completer<void>();
  Future<void> get stopped => _stopped.future;
  @override
  set visible(bool value) {
    _visible = value;
    _post(value);
  }

  @override
  void close() {
    _closed = true;
    _post(null);
  }

  @override
  void localPointer(bool local) {
    if (!local && _buttons != 0) pointer(_x, _y, 0);
  }

  @override
  Future<void> run({String? password}) =>
      _run(password).whenComplete(_stopped.complete);
  Future<void> _run(String? password) async {
    if (!rdpAvailable) throw const Problem('RDP is unavailable in this build.');
    final interactive = device.interactive;
    if ((!interactive &&
            (password == null ||
                password.isEmpty ||
                password.contains('\x00'))) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(device.fingerprint)) {
      throw const Problem('Verify the RDP certificate and login first.');
    }
    _wake = _wakeNew();
    if (_wake == nullptr) {
      throw const Problem('Could not start Remote Desktop.');
    }
    final messages = ReceivePort();
    final exited = ReceivePort();
    Future<void>? joined;
    try {
      await Isolate.spawn(_worker, (
        uri: endpoint ?? device.address,
        account: interactive ? '' : device.username,
        password: interactive ? '' : password!,
        signIn: device.signIn,
        pin: device.fingerprint,
        results: messages.sendPort,
        wake: _wake.address,
      ), onExit: exited.sendPort);
      joined = exited.first.then((_) => messages.sendPort.send(null));
      await for (final message in messages) {
        if (message == null) break;
        if (message is SendPort) {
          _commands = message;
          _post(_closed ? null : _visible);
          continue;
        }
        if (_closed) continue;
        if (message is String) throw Problem(message);
        if (message is CursorShape) {
          onCursor?.call(message);
        } else if (message == true) {
          onCursor?.call(null);
        } else if (message case (bool success,)) {
          final ack = _pasteAck;
          if (ack != null && !ack.isCompleted) {
            if (success) {
              ack.complete();
            } else {
              ack.completeError(
                const Problem(
                  'Clipboard sharing is unavailable on this RDP host.',
                ),
              );
            }
          }
        } else if (message case (String text,)) {
          if (onClipboard != null) {
            onClipboard!(text);
          } else {
            onClipboardChange?.call(text);
          }
        } else if (message case (
          int w,
          int h,
          List<(int, int, int, int)> regions,
          TransferableTypedData data,
        )) {
          applyFrame(w, h, regions, data.materialize().asUint32List());
          meter?.frame();
          frame(pixels.buffer.asUint8List(), w, h);
          _post(meter?.limit ?? 60);
        }
      }
      if (!_closed) throw const Problem('RDP session ended.');
    } finally {
      close();
      // Even if a frame callback threw, the worker may still be waiting on
      // the handle. Only the UI isolate signals and frees it.
      await joined;
      _commands = null;
      exited.close();
      messages.close();
      _wakeFree(_wake);
      _wake = nullptr;
    }
  }

  void applyFrame(
    int w,
    int h,
    List<(int, int, int, int)> regions,
    Uint32List data,
  ) {
    final resized = w != width || h != height;
    if (resized) {
      width = w;
      height = h;
      changed.clear();
    }
    if (regions.length == 1 && regions.first == (0, 0, w, h)) {
      pixels = data;
      mark(0, 0, w, h);
      return;
    }
    if (resized) pixels = Uint32List(w * h);
    int src = 0;
    for (final (x, y, rw, rh) in regions) {
      if (rw == w) {
        pixels.setRange(y * w, (y + rh) * w, data, src);
      } else {
        for (int j = 0; j < rh; j++) {
          final start = (y + j) * w + x;
          pixels.setRange(start, start + rw, data, src + j * rw);
        }
      }
      src += rw * rh;
      mark(x, y, rw, rh);
    }
  }

  int _x = 0, _y = 0;
  void _send(List<(int, int, int, int)> packet) {
    if (_closed) return;
    meter?.input();
    _post(packet);
  }

  @override
  void pointer(int x, int y, int buttons) {
    _x = x;
    _y = y;
    _send([
      for (final flag in rdpMouseFlags(_buttons, buttons)) (0, flag, x, y),
    ]);
    _buttons = buttons & 7;
  }

  Iterable<(int, int, int, int)> _stroke(
    int key,
    bool down, {
    bool text = false,
  }) sync* {
    final scan = rdpScanCode(key);
    if (scan != null && (!text || key >= 0xff00 && key <= 0xffff)) {
      yield (1, scan, down ? 1 : 0, 0);
      return;
    }
    final rune = key & 0xffffff;
    if (rune < 32 || rune > 0x10ffff || key >= 0xff00 && key <= 0xffff) return;
    for (final unit in String.fromCharCode(rune).codeUnits) {
      yield (2, unit, down ? 1 : 0, 0);
    }
  }

  @override
  void key(int keysym, bool down) => _send(_stroke(keysym, down).toList());
  @override
  void chord(int code, List<int> modifiers) => _send([
    for (final m in modifiers) ..._stroke(m, true),
    ..._stroke(code, true),
    ..._stroke(code, false),
    for (final m in modifiers.reversed) ..._stroke(m, false),
  ]);
  @override
  void typeKeys(Iterable<int> keys) => _send([
    for (final k in keys) ...[
      ..._stroke(k, true, text: true),
      ..._stroke(k, false, text: true),
    ],
  ]);
  @override
  void sendClipboard(String text) {
    _post(text.replaceAll(RegExp(r'\r?\n'), '\r\n'));
  }

  Future<void> preparePaste(String text) async {
    if (_pasteAck != null) {
      throw const Problem('A clipboard transfer is already in progress.');
    }
    if (text.contains('\x00') || text.length >= 1024 * 1024) {
      throw const Problem('RDP accepts up to 2 MB of Unicode text.');
    }
    final ack = _pasteAck = Completer<void>();
    try {
      sendClipboard(text);
      await ack.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw const Problem('RDP clipboard did not respond.'),
      );
    } finally {
      _pasteAck = null;
    }
  }

  @override
  void watchClipboard(void Function(String?)? listener) {
    super.watchClipboard(listener);
    requestCopy(listener != null);
  }

  void requestCopy(bool enabled) {
    _post([(3, enabled || onClipboardChange != null ? 1 : 0, 0, 0)]);
  }
}
