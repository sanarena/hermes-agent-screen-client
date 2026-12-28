import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'hermes.dart';
import 'library.dart';
import 'peer_signal.dart';
import 'peer_desktop.dart';
import 'processor.dart';
import 'transfers.dart' show fileBridge, validRelativeName;

bool get canHostDesktop =>
    Platform.isMacOS || Platform.isLinux || Platform.isWindows;
String get hostTitle =>
    Platform.isMacOS ? 'Host this Mac' : 'Host this computer';
const portalDisplay = 'hs-wayland';

Future<Map<String, String>> hostDisplays() async {
  if (Platform.isMacOS) return {};
  if (Platform.isLinux &&
      await hostPlatform.invokeMethod<bool>('wayland') == true) {
    return {portalDisplay: 'Choose in the system dialog'};
  }
  final sources = await desktopCapturer.getSources(types: [SourceType.Screen]);
  return {
    for (final source in sources)
      if (source.type == SourceType.Screen && source.id.isNotEmpty)
        source.id: source.name,
  };
}

class PeerHost extends ChangeNotifier {
  static const _identityKey = 'webrtc.host.identity.v1',
      _devicesKey = 'webrtc.host.devices.v1';
  PeerIdentity? _identity;
  final _trusted = <String, String>{};
  HttpServer? _server;
  _HostCall? _call;
  String? code, notice;
  int _failures = 0;
  Timer? _expiry;
  bool _disposed = false, _busy = false, _writing = false;
  bool get busy => _busy;
  bool get running => _server != null;
  String? get connected => _call?.name;
  bool get allowControl => _control;
  bool _control = false;
  bool _native = false;
  String? _source;
  String? _lastStatus;
  void _publishStatus() {
    if (!_native) return;
    final value = !running
        ? null
        : connected == null
        ? 'Hosting · $endpoint'
        : '${allowControl ? "Control allowed" : "Viewing"} · $connected';
    if (value == _lastStatus) return;
    _lastStatus = value;
    unawaited(
      hostPlatform.invokeMethod<void>('status', value).catchError((_) {
        if (running) stop();
      }),
    );
  }

  String get endpoint => '${_server!.address.address}:${_server!.port}';
  String get pin => _identity!.pin;
  Map<String, String> get devices => Map.unmodifiable(_trusted);
  void _update() {
    _publishStatus();
    if (!_disposed) notifyListeners();
  }

  Future<void> start(
    InternetAddress address, {
    required bool control,
    String? source,
  }) async {
    if (!canHostDesktop || !privateNetwork(address)) {
      throw const Problem('Choose a private LAN or VPN address.');
    }
    if (running || busy || _disposed) return;
    _busy = true;
    final portal = Platform.isLinux && source == portalDisplay;
    notice = null;
    _update();
    try {
      if (!Platform.isMacOS) {
        final displays = await hostDisplays();
        if (source == null || !displays.containsKey(source)) {
          throw const Problem('Select an available display first.');
        }
        if (portal) {
          try {
            final granted = await hostPlatform
                .invokeMethod<bool>('requestPortal', control)
                .timeout(const Duration(minutes: 2));
            if (granted != true) {
              throw const Problem('Screen sharing was denied.');
            }
          } on PlatformException catch (e) {
            throw Problem(
              e.message ?? 'Wayland screen sharing is unavailable.',
            );
          } on TimeoutException {
            throw const Problem(
              'Screen sharing timed out. Start again to choose a monitor.',
            );
          }
        } else if (control) {
          final index = displays.keys.toList().indexOf(source);
          if (await hostPlatform.invokeMethod<bool>('authorize', index) !=
              true) {
            throw Problem(
              Platform.isLinux
                  ? 'Control needs an X11 session with XTEST enabled. You can still share in view-only mode.'
                  : 'Input is unavailable on the selected monitor.',
            );
          }
        }
        _source = source;
      } else {
        final access = await hostPlatform.invokeMapMethod<String, bool>(
          'authorize',
          control,
        );
        if (access?['screen'] != true) {
          throw const Problem(
            'Allow Screen Recording for Hermes Screens in System Settings, then reopen the app.',
          );
        }
        if (control && access?['input'] != true) {
          throw const Problem(
            'Allow this app to control the Mac in Privacy & Security, or start with remote control off.',
          );
        }
      }
      final stored = await Server.storage.read(key: _identityKey);
      if (stored != null) {
        final data = jsonDecode(stored);
        _identity = PeerIdentity(data[0], data[1]);
      }
      if (stored == null || _identity!.expired) {
        // Never trust a previous identity's pairings after rotation.
        await Server.storage.delete(key: _devicesKey);
        if (stored != null) {
          notice = 'The old certificate expired. Remove the old cards and pair again.';
        }
        _identity = await PeerIdentity.create();
        await Server.storage.write(
          key: _identityKey,
          value: jsonEncode([_identity!.certificate, _identity!.key]),
        );
      }
      final saved = await Server.storage.read(key: _devicesKey);
      _trusted
        ..clear()
        ..addAll(
          saved == null
              ? <String, String>{}
              : Map<String, String>.from(jsonDecode(saved)),
        );
      if (_disposed) return;
      _native = true;
      await _listen(address, peerPort, control);
      if (!running) return;
      if (_native) {
        hostPlatform.setMethodCallHandler((call) async {
          if (call.method == 'stop') {
            if (portal) {
              notice = 'Wayland sharing ended. Check your desktop permissions and PipeWire, then start hosting again.';
            }
            stop();
          }
        });
      }
      if (_trusted.isEmpty) invite();
    } finally {
      if (portal && !running) {
        await hostPlatform
            .invokeMethod<void>('cancelPortal')
            .catchError((_) {});
      }
      _busy = false;
      _update();
    }
  }

  @visibleForTesting
  Future<void> bindTest(PeerIdentity identity, {bool control = false}) async {
    _identity = identity;
    await _listen(InternetAddress.loopbackIPv4, 0, control);
    invite();
  }

  Future<void> _listen(InternetAddress address, int port, bool control) async {
    final server = await HttpServer.bindSecure(
      address,
      port,
      _identity!.context,
      backlog: 8,
    );
    if (_disposed) {
      await server.close(force: true);
      return;
    }
    _control = control;
    _server = server;
    server.idleTimeout = const Duration(seconds: 15);
    server.listen((request) => _handle(request, server), onError: (_) {});
    _update();
  }

  void invite() {
    if (!running || connected != null) return;
    final random = Random.secure();
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    code = List.generate(12, (_) => chars[random.nextInt(chars.length)]).join();
    _failures = 0;
    _expiry?.cancel();
    _expiry = Timer(const Duration(minutes: 2), cancelInvite);
    _update();
  }

  void cancelInvite() {
    code = null;
    _expiry?.cancel();
    _update();
  }

  Future<void> _save() =>
      Server.storage.write(key: _devicesKey, value: jsonEncode(_trusted));
  Future<void> revoke(String id) async {
    if (_call?.id == id) disconnect();
    _trusted.remove(id);
    _update();
    await _save();
  }

  void disconnect([String? reason]) {
    final call = _call;
    _call = null;
    if (call != null) unawaited(call.close());
    notice = reason;
    _update();
  }

  void stop() {
    final server = _server;
    _server = null;

    _control = false;
    cancelInvite();
    disconnect();
    unawaited(server?.close(force: true));
    if (_native) {
      hostPlatform.setMethodCallHandler(null);
      _native = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    stop();
    super.dispose();
  }

  Future<void> _handle(HttpRequest r, HttpServer server) async {
    final out = r.response;
    out.headers.set('Cache-Control', 'no-store');
    void deny(int status) {
      out.statusCode = status;
    }

    bool current() => server == _server && !_disposed;
    try {
      final ip = r.connectionInfo?.remoteAddress;
      if (!current() ||
          ip == null ||
          !(server.address.isLoopback ? ip.isLoopback : privateNetwork(ip)) ||
          r.method != 'POST' ||
          r.headers.value('Origin') != null ||
          r.uri.hasQuery) {
        return deny(403);
      }
      final path = r.uri.path;
      if (path == '/pair') {
        if (code == null || _writing || _call != null) return deny(401);
        final data = jsonDecode(utf8.decode(await bounded(r, 1024))) as Json;
        if (!current() || code == null || _writing || _call != null) {
          return deny(401);
        }
        if (data['code'] != code) {
          if (++_failures >= 5) {
            cancelInvite();
            return deny(429);
          }
          return deny(401);
        }
        final token = peerSecret(), id = digest(token);
        final os = switch (data['name']) {
          'ios' => 'iPhone / iPad',
          'macos' => 'Mac',
          'android' => 'Android',
          'windows' => 'Windows',
          'linux' => 'Linux',
          _ => 'Desktop',
        };
        _writing = true;
        cancelInvite();
        try {
          _trusted[id] = '$os · ${ip.address}';
          await _save();
          if (current()) out.write(jsonEncode({'token': token}));
        } catch (_) {
          _trusted.remove(id);
          rethrow;
        } finally {
          _writing = false;
          _update();
        }
        return;
      }
      final auth = r.headers.value('Authorization') ?? '';
      if (!auth.startsWith('Bearer ')) return deny(401);
      final id = digest(auth.substring(7));
      if (path == '/connect') {
        if (!_trusted.containsKey(id)) return deny(401);
        if (_call != null) return deny(409);
        final data =
            jsonDecode(utf8.decode(await bounded(r, maxSignal))) as Json;
        if (!current() || !_trusted.containsKey(id)) return deny(401);
        if (_call != null) return deny(409);
        final sdp = data['sdp'] as String;
        if (!sdp.contains('m=video ') ||
            sdp.contains('m=audio ') ||
            !sdp.contains('a=recvonly') ||
            !sdp.contains('m=application ')) {
          return deny(400);
        }
        late final _HostCall call;
        call = _HostCall(
          id,
          '${_trusted[id]!.split(' · ').first} · ${ip.address}',
          _control,
          () {
            if (_call == call) disconnect('Viewer disconnected.');
          },
        );
        _call = call;
        notice = null;
        cancelInvite();
        try {
          final answer = await call
              .answer(sdp, _source, compact: data['compact'] == true)
              .timeout(const Duration(seconds: 18));
          if (!current() || _call != call) return deny(403);
          out.write(
            jsonEncode({
              'sdp': answer,
              'session': call.ticket,
              'control': call.control,
              'platform': Platform.operatingSystem,
            }),
          );
        } catch (_) {
          if (_call == call) {
            disconnect(
              _source == portalDisplay
                  ? 'Could not open the selected Wayland display. Check PipeWire and restart sharing.'
                  : 'Could not start screen capture. Check screen recording permission.',
            );
          }
          return deny(503);
        }
        return;
      }
      final call = _call;
      if (call == null || !call.active || digest(call.ticket) != id) {
        return deny(403);
      }
      if (call.transferring) return deny(409);
      call.transferring = true;
      try {
        await call.transfer(r);
      } finally {
        call.transferring = false;
      }
    } on FileSystemException {
      try {
        deny(409);
      } catch (_) {}
    } catch (_) {
      try {
        deny(400);
      } catch (_) {}
    } finally {
      try {
        await out.close();
      } catch (_) {}
    }
  }
}

class _HostCall {
  final String id, name, ticket = peerSecret();
  final bool control;
  final VoidCallback end;
  _HostCall(this.id, this.name, this.control, this.end);
  RTCPeerConnection? _peer;
  RTCDataChannel? _input;
  MediaStream? _capture;
  RTCRtpSender? _sender;
  Timer? _deadline, _throttle;
  bool closed = false,
      transferring = false,
      _enabled = false,
      _choosing = false;
  bool get active => !closed && control && _enabled;
  int _requested = 60, _current = 0;
  bool _portal = false;
  double _scale = 1;
  Future<String> answer(
    String offer,
    String? source, {
    required bool compact,
  }) async {
    _deadline = Timer(const Duration(seconds: 30), end);
    final peer = await newPeer();
    if (closed) {
      await peer.close();
      await peer.dispose();
      throw StateError('closed');
    }
    _peer = peer;
    peer.onConnectionState = (state) {
      if (closed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _deadline?.cancel();
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _release();
        _deadline?.cancel();
        _deadline = Timer(const Duration(seconds: 6), end);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        end();
      }
    };
    peer.onDataChannel = (channel) {
      if (closed || channel.label != 'input' || _input != null) {
        channel.close();
        return;
      }
      _input = channel;
      channel.onMessage = (m) {
        if (closed || m.isBinary || m.text.length > 4096) return;
        try {
          final data = jsonDecode(m.text) as List;
          switch (data.first) {
            case 'close':
              end();
            case 'ping':
              if (data.length == 2 && data[1] is int) {
                unawaited(
                  channel
                      .send(
                        RTCDataChannelMessage(jsonEncode(['pong', data[1]])),
                      )
                      .catchError((_) {}),
                );
              }
            case 'rate':
              _requested = (data[1] as int).clamp(1, 60);
              unawaited(_pace());
            case 'enable':
              if (control && data[1] == true) {
                _enabled = true;
              } else {
                _release();
              }
            case 'pointer' || 'key':
              if (active && !_choosing) {
                unawaited(
                  hostPlatform.invokeMethod<void>('input', data).catchError((
                    _,
                  ) {
                    end();
                  }),
                );
              }
          }
        } catch (_) {
          end();
        }
      };
      channel.onDataChannelState = (s) {
        if (s == RTCDataChannelState.RTCDataChannelClosed && !closed) end();
      };
    };
    // Use only the video transceiver and input channel offered by the viewer.
    await peer.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    if (closed) throw StateError('closed');
    _portal = Platform.isLinux && source == portalDisplay;
    final monitor = source == null || _portal
        ? null
        : (await hostDisplays()).keys.toList().indexOf(source);
    if (monitor != null && monitor < 0) {
      throw const Problem('The selected display is no longer available.');
    }
    if (closed) throw StateError('closed');
    final stream = await navigator.mediaDevices.getDisplayMedia({
      'audio': false,
      'video': {
        if (source != null) 'deviceId': {'exact': source},
        'mandatory': {'frameRate': 60.0},
      },
    });
    if (closed) {
      await _stop(stream);
      throw StateError('closed');
    }
    _capture = stream;
    final track = stream.getVideoTracks().single;
    track.onEnded = end;
    _sender = await peer.addTrack(track, stream);
    if (closed) throw StateError('closed');
    final answer = await localDescription(
      peer,
      await peer.createAnswer(const {}),
    );
    if (closed) throw StateError('closed');
    // Fetch negotiated encodings. Some native senders have none at addTrack.
    try {
      final senders = await peer.getSenders();
      if (senders.length == 1) _sender = senders.single;
      if (compact && Platform.isMacOS) {
        final edge = await hostPlatform.invokeMethod<int>(
          'captureEdge',
          track.id,
        );
        if (edge != null) _scale = max(1.0, edge / 1920);
      }
    } catch (_) {
      // Keep native resolution on older hosts.
    }
    if (closed) throw StateError('closed');
    if (_portal) {
      await hostPlatform.invokeMethod<void>('portalCapture');
      if (closed) throw StateError('closed');
    }
    if (control) await hostPlatform.invokeMethod<void>('arm', monitor);
    if (closed) {
      _release();
      throw StateError('closed');
    }
    _throttle = Timer.periodic(const Duration(seconds: 2), (_) => _pace());
    await _pace();
    return answer;
  }

  bool _changing = false;
  Future<void> _pace() async {
    final target = min(_requested, Processor.local.limit);
    if (_changing || closed || target == _current || _sender == null) return;
    _changing = true;
    try {
      if (_portal) await hostPlatform.invokeMethod<void>('portalRate', target);
      if (closed) return;
      final params = _sender!.parameters;
      if (params.encodings?.isNotEmpty == true) {
        for (final e in params.encodings!) {
          e.maxFramerate = target;
          e.scaleResolutionDownBy = _scale;
          e.maxBitrate = target <= 10
              ? 2500000
              : _scale > 1
              ? 12000000
              : 18000000;
        }
        if (await _sender!.setParameters(params)) _current = target;
      }
    } catch (_) {
      /* The native encoder also adapts to bandwidth. */
    } finally {
      _changing = false;
    }
  }

  void _release() {
    _enabled = false;
    if (control) {
      unawaited(hostPlatform.invokeMethod<void>('release').catchError((_) {}));
    }
  }

  Future<void> _stop(MediaStream stream) async {
    for (final t in stream.getTracks()) {
      await t.stop();
    }
    await stream.dispose();
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    _deadline?.cancel();
    _throttle?.cancel();
    _release();
    if (control || _portal) {
      unawaited(hostPlatform.invokeMethod<void>('disarm').catchError((_) {}));
    }
    try {
      if (_capture != null) {
        await _stop(_capture!).timeout(const Duration(seconds: 2));
      }
    } catch (_) {}
    try {
      await _input?.close();
    } catch (_) {}
    try {
      await _peer?.close();
      await _peer?.dispose();
    } catch (_) {}
  }

  Future<T> _choose<T>(Future<T> Function() pick) async {
    _choosing = true;
    try {
      await hostPlatform.invokeMethod<void>('release');
      if (!active) throw const Problem('Transfer stopped.');
      return await pick();
    } finally {
      _choosing = false;
    }
  }

  Future<void> transfer(HttpRequest r) async {
    final out = r.response;
    final path = r.uri.path;
    if (path == '/paste') {
      final bytes = await bounded(r, maxMedia);
      if (!active || bytes.isEmpty) {
        out.statusCode = 403;
        return;
      }
      if (r.headers.value('X-Kind') == 'text') {
        await Clipboard.setData(ClipboardData(text: utf8.decode(bytes)));
      } else if (pcDesktop) {
        await writeDesktopImage(bytes, allowed: () => active);
      } else {
        await hostPlatform.invokeMethod<void>('pasteMedia', bytes);
      }
      if (active) await hostPlatform.invokeMethod<void>('shortcut', 'v');
    } else if (path == '/copy') {
      final counter = pcDesktop ? hostPlatform : fileBridge;
      final before = await counter.invokeMethod<int>('count');
      if (!active) {
        out.statusCode = 403;
        return;
      }
      await hostPlatform.invokeMethod<void>('shortcut', 'c');
      for (int i = 0; i < 40 && active; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 45));
        if (await counter.invokeMethod<int>('count') == before) continue;
        if (!active) break;
        if (pcDesktop) {
          final png = await readDesktopImage();
          final text = png == null
              ? (await Clipboard.getData(Clipboard.kTextPlain))?.text
              : null;
          final value = png ?? utf8.encode(text ?? '');
          if (!active || value.isEmpty || value.length > maxMedia) break;
          out.headers.set('X-Kind', png == null ? 'text' : 'png');
          out.add(value);
          return;
        }
        final data = await hostPlatform.invokeMapMethod<String, dynamic>(
          'copied',
        );
        if (!active || data == null) break;
        out.headers.set('X-Kind', data['kind']);
        out.add(data['bytes'] as Uint8List);
        return;
      }
      out.statusCode = 403;
    } else if (path == '/send') {
      final name = utf8.decode(
        base64Url.decode(r.headers.value('X-Name') ?? ''),
      );
      if (name.contains('/') ||
          !validRelativeName(name) ||
          r.contentLength < 0 ||
          r.contentLength > maxPeerFile) {
        out.statusCode = 400;
        return;
      }
      final folder = await _choose(peerDestination);
      if (!active || folder == null) {
        out.statusCode = 403;
        return;
      }
      await savePeerFile(
        File('$folder/$name'),
        r,
        r.contentLength,
        () => active,
      );
    } else if (path == '/receive') {
      final files = await _choose(() => choosePeerFiles(one: true));
      if (!active || files == null || files.length != 1) {
        out.statusCode = 403;
        return;
      }
      final file = File(files.single);
      final size = await file.length(), name = file.uri.pathSegments.last;
      if (size > maxPeerFile || !validRelativeName(name) || !active) {
        out.statusCode = 400;
        return;
      }
      out.headers.set('X-Name', base64Url.encode(utf8.encode(name)));
      out.contentLength = size;
      await out.addStream(file.openRead().takeWhile((_) => active));
    } else {
      out.statusCode = 404;
    }
  }
}
