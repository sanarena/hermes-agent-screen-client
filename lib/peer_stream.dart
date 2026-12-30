import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'clipboard_sync.dart';
import 'direct.dart';
import 'hermes.dart';
import 'peer_cursor.dart';
import 'peer_signal.dart';
import 'peer_files.dart';
import 'peer_recovery.dart';
import 'relay.dart';
import 'peer_desktop.dart';
import 'rfb.dart';
import 'streaming.dart';
import 'transfers.dart' show validRelativeName;

enum AndroidNavigation { back, home, recent }

/// Negotiate input independently of the platform running the viewer.
/// The original Mac host omitted the platform field.
class PeerCapabilities {
  final bool mac, android, ios, control, batches, quick;
  final bool _typing, _sync, _cursor, _touchDrag;
  PeerCapabilities(Json answer)
    : mac = answer['platform'] == null || answer['platform'] == 'macos',
      android = answer['platform'] == 'android',
      ios = answer['platform'] == 'ios',
      control = answer['platform'] != 'ios' && answer['control'] == true,
      batches = answer['fileBatches'] == 1,
      quick = answer['fileBatches'] == 1 && answer['fileClipboard'] == true,
      _cursor = answer['cursorShape'] == 1,
      _touchDrag = answer['touchDrag'] == true,
      _sync = answer['clipboardSync'] == true,
      _typing = answer['typing'] == true;
  bool get separateCursor => mac && control && _cursor;
  bool get touchDrag => mac && control && _touchDrag;
  bool get clipboardSync => control && !ios && !android && _sync;
  bool get androidTyping => android && control && _typing;
}

class PeerStream extends DesktopStream {
  PeerStream(this.device, super.frame, {this.resumeId});
  String? resumeId;
  bool _interrupted = false, _hostEnded = false, _returning = false;
  bool get recoverable =>
      !_hostEnded && _interrupted && (resumeId?.isNotEmpty ?? _returning);
  late final _health = PeerLiveness((id) => _send(['ping', id]), interrupt);
  final DirectDevice device;
  final renderer = RTCVideoRenderer();
  late final _signal = PeerSignal(device.address, device.fingerprint);
  final _done = Completer<void>(), _stopped = Completer<void>();
  Future<void> get stopped => _stopped.future;
  RelayMedia? _media;
  RTCPeerConnection? _peer;
  RTCDataChannel? _input;
  MediaStreamTrack? _track;
  String? _ticket;
  PeerCapabilities _host = PeerCapabilities(const {});
  bool get separateCursor => _host.separateCursor;
  bool get macHost => _host.mac;
  bool get androidHost => _host.android;
  bool get iosHost => _host.ios;
  bool get androidTyping => _host.androidTyping;
  bool get allowControl => _host.control;
  bool get fileBatches => _host.batches;
  bool get quickFiles =>
      _host.quick && !iosHost && !androidHost && allowControl;
  bool get canTransfer =>
      _ticket != null &&
      !_done.isCompleted &&
      ((iosHost || androidHost) ? fileBatches && _visible : _enabled);
  PeerFileJob fileJob(
    String mode, {
    List<String>? paths,
    String? destination,
    FileOffer? offer,
    int? revision,
  }) {
    if (!canTransfer || !fileBatches) {
      throw const Problem('File transfer unavailable.');
    }
    return PeerFileJob(
      PeerSignal(device.address, device.fingerprint),
      _ticket!,
      () => canTransfer,
      mode,
      paths: paths,
      destination: destination,
      offer: offer,
      revision: revision,
    );
  }

  bool get supportsSync => _host.clipboardSync;
  int _subscription = 0;
  @override
  void watchClipboard(void Function(String?)? listener) {
    super.watchClipboard(listener);
    _subscription++;
    _monitor();
  }

  void _monitor() {
    if (supportsSync) {
      _send([
        'monitor',
        _enabled && onClipboardChange != null ? _subscription : 0,
      ]);
    }
  }

  Future<ClipboardItem?> syncClipboard(ClipboardItem? item) async {
    if (!supportsSync || !_enabled || onClipboardChange == null) return null;
    final id = _subscription;
    final response = await _signal.post(
      item == null ? '/clipboard/read' : '/clipboard/write',
      token: _ticket,
      data: item?.bytes,
      type: item?.kind,
      subscription: id,
    );
    final bytes = await bounded(response, maxMedia);
    if (item != null || id != _subscription || !_enabled) return null;
    return ClipboardItem.checked(response.headers.value('X-Kind'), bytes);
  }

  void navigate(AndroidNavigation destination) {
    if (androidHost && _enabled) _send(['navigate', destination.name]);
  }

  bool _local = false, _visible = true;
  bool get _enabled => allowControl && _local && _visible && !_done.isCompleted;
  Timer? _timer;
  int _lastRate = 0, _bytes = 0, _frames = 0;
  bool _polling = false;
  void _reply(RTCDataChannelMessage m) {
    if (m.isBinary) {
      if (_enabled && separateCursor) {
        final shape = peerCursor(m.binary);
        if (shape != null) onCursor?.call(shape);
      }
      return;
    }
    if (m.text.length > 80) return;
    try {
      final message = jsonDecode(m.text);
      if (message is List &&
          message.length == 2 &&
          message.first == 'clipboard' &&
          message.last == _subscription &&
          supportsSync &&
          _enabled) {
        onClipboardChange?.call(null);
      } else if (message case ['pong', final id]) {
        final ms = _health.pong(id);
        if (ms != null) meter?.latency = max(1, ms);
      } else if (message case ['ready']) {
        _update();
      } else if (message case ['ended']) {
        _hostEnded = true;
        close();
      }
    } on FormatException {
      // Ignore unknown messages from other host versions.
    }
  }

  void _send(List<dynamic> event) {
    final input = _input;
    if (input?.state != RTCDataChannelState.RTCDataChannelOpen ||
        _done.isCompleted) {
      return;
    }
    unawaited(
      input!.send(RTCDataChannelMessage(jsonEncode(event))).catchError((_) {
        interrupt();
      }),
    );
  }

  void _update() {
    _send(['enable', _enabled]);
    _monitor();
    _lastRate = 0;
    _pace();
  }

  void _pace() {
    final rate = _visible ? (meter?.limit ?? 60) : 1;
    if (rate == _lastRate) return;
    _lastRate = rate;
    _send(['rate', rate]);
  }

  Future<void> _stats() async {
    _pace();
    if (!_visible || _done.isCompleted) return;
    if (_input?.state == RTCDataChannelState.RTCDataChannelOpen) {
      _health.probe();
    }
    if (_polling) return;
    _polling = true;
    try {
      for (final report in await _peer!.getStats()) {
        if (report.type != 'inbound-rtp') continue;
        final n = report.values['framesDecoded'],
            b = report.values['bytesReceived'];
        if (n is! num || b is! num) continue;
        meter?.received(max(0, b.toInt() - _bytes));
        for (int i = 0; i < min(180, n.toInt() - _frames); i++) {
          meter?.frame();
          meter?.painted();
        }
        _frames = n.toInt();
        _bytes = b.toInt();
      }
    } catch (_) {
      /* Stats are optional on older WebRTC builds. */
    } finally {
      _polling = false;
    }
  }

  @override
  set visible(bool value) {
    if (_visible == value) return;
    _visible = value;
    _update();
    _health.visibility(
      value,
      ready: _input?.state == RTCDataChannelState.RTCDataChannelOpen,
    );
  }

  @override
  void localPointer(bool local) {
    _local = local;
    _update();
  }

  void interrupt() {
    if (_done.isCompleted) return;
    _returning = _health.returning;
    _interrupted = true;
    close();
  }

  @override
  void close() {
    if (_done.isCompleted) return;
    _send([_interrupted && resumeId != null ? 'interrupted' : 'close']);
    _health.close();
    _done.complete();
    _media?.close();
    _timer?.cancel();
    _signal.close();
  }

  void _resize() {
    final w = renderer.videoWidth, h = renderer.videoHeight;
    if (_done.isCompleted || w <= 0 || h <= 0 || width == w && height == h) {
      return;
    }
    width = w;
    height = h;
    frame(Uint8List(0), w, h);
  }

  @override
  Future<void> run({String? password}) async {
    try {
      if (password == null) throw const Problem('Pair with the host first.');
      await renderer.initialize();
      if (_done.isCompleted) return;
      renderer.onFirstFrameRendered = _resize;
      renderer.onResize = _resize;
      final peer = _peer = await newPeer();
      if (_done.isCompleted) return;
      peer.onConnectionState = (s) {
        if (_done.isCompleted) return;
        if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
          _health.disconnected();
        } else if (s ==
            RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _update();
        } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
            s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
          interrupt();
        }
      };
      peer.onTrack = (event) {
        if (event.streams.isEmpty ||
            _done.isCompleted ||
            event.track.kind != 'video') {
          return;
        }
        _track = event.track;
        renderer.srcObject = event.streams.first;
      };
      final tx = await peer.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      try {
        final codecs = (await getRtpSenderCapabilities('video')).codecs;
        if (codecs != null && codecs.any((c) => c.mimeType == 'video/H264')) {
          await tx.setCodecPreferences([
            ...codecs.where((c) => c.mimeType == 'video/H264'),
            ...codecs.where((c) => c.mimeType != 'video/H264'),
          ]);
        }
      } catch (_) {
        /* Use the platform's default codec order. */
      }
      if (_done.isCompleted) return;
      final channel = _input = await peer.createDataChannel(
        'input',
        RTCDataChannelInit()..ordered = true,
      );
      channel.onMessage = _reply;
      channel.onDataChannelState = (s) {
        if (s == RTCDataChannelState.RTCDataChannelOpen) {
          _update();
          _health.probe();
        }
        if (s == RTCDataChannelState.RTCDataChannelClosed) interrupt();
      };
      // The plugin defaults to asking for audio even for a video-only session.
      final offer = await localDescription(
        peer,
        await peer.createOffer(const {}),
      );
      if (_done.isCompleted) return;
      final route = relayId(device.address);
      if (route != null) {
        final m = _media = RelayMedia();
        await m.prepare(offer);
        if (_done.isCompleted) {
          m.close();
          return;
        }
      }
      final answer = await _signal.request('/connect', {
        'resume': ?resumeId,
        'cursorShape': 1,
        'sdp': route == null ? offer : RelayMedia.withoutCandidates(offer),
        'compact':
            (Platform.isIOS || Platform.isAndroid) &&
            meter?.mode != StreamMode.quality,
      }, token: password);
      if (_done.isCompleted) return;
      _ticket = answer['session'] as String;
      resumeId = answer['resume'] as String?;
      _health.visibility(_visible);
      _host = PeerCapabilities(answer);
      var remote = answer['sdp'] as String;
      if (route != null) {
        await _media!.join(route, answer['media'] as String, interrupt);
        remote = _media!.remote(remote);
      }
      await peer.setRemoteDescription(RTCSessionDescription(remote, 'answer'));
      if (!_done.isCompleted) {
        _timer = Timer.periodic(const Duration(seconds: 1), (_) => _stats());
      }
      await _done.future;
      if (width == 0) {
        throw Problem(
          route == null
              ? 'WebRTC disconnected before the first frame. Check your LAN or VPN.'
              : 'Paired, but the video link failed. Check the internet connection on both devices and try again.',
          // A new call would reopen the system sharing prompt.
          route == null ? 502 : 503,
        );
      }
    } finally {
      close();
      try {
        await _input?.close();
      } catch (_) {}
      try {
        await renderer.dispose();
      } catch (_) {}
      try {
        await _peer?.close();
        await _peer?.dispose();
      } catch (_) {}
      _stopped.complete();
    }
  }

  Future<Uint8List?> preview() async {
    final track = _track;
    if (track == null || _done.isCompleted) return null;
    // The plugin's default capture path is shared by all viewer windows.
    final tmp = await Directory.systemTemp.createTemp('rtc-frame-');
    try {
      final file = File('${tmp.path}/preview.jpg');
      await WebRTC.invokeMethod('captureFrame', {
        'trackId': track.id,
        'peerConnectionId': (track as dynamic).peerConnectionId,
        'path': file.path,
      }).timeout(const Duration(seconds: 4));
      return await file.readAsBytes();
    } finally {
      await tmp.delete(recursive: true);
    }
  }

  @override
  void pointer(int x, int y, int buttons, {bool dragging = false}) {
    if (_enabled) {
      meter?.input();
      _send([
        dragging && _host.touchDrag ? 'drag' : 'pointer',
        (x / max(1, width - 1)).clamp(0.0, 1.0),
        (y / max(1, height - 1)).clamp(0.0, 1.0),
        buttons,
        if (androidHost) ...[width, height],
      ]);
    }
  }

  @override
  void key(int keysym, bool down) {
    if (!_enabled) return;
    meter?.input();
    _send(['key', keysym, down]);
  }

  @override
  void chord(int code, List<int> modifiers) {
    for (final m in modifiers) {
      key(m, true);
    }
    key(code, true);
    key(code, false);
    for (final m in modifiers.reversed) {
      key(m, false);
    }
  }

  @override
  void typeKeys(Iterable<int> keys) {
    for (final code in keys) {
      chord(code, const []);
    }
  }

  @override
  void sendClipboard(String text) {
    unawaited(transfer(text, null).then<void>((_) {}).catchError((_) {}));
  }

  Future<Object?> transfer(String? text, Uint8List? media) async {
    if (!_enabled) throw const Problem('Take control first.');
    if (androidHost) {
      if (text == null || media != null) {
        throw const Problem(
          'Android supports sending text to an open field only.',
        );
      }
      if (!androidTyping) {
        throw const Problem(
          'Use the phone’s on-screen keyboard on Android 12 and earlier.',
        );
      }
      if (text.length > 2048 || jsonEncode(['text', text]).length > 4096) {
        throw const Problem('Send a shorter message to this phone.');
      }
      _send(['text', text]);
      return null;
    }
    final data = media ?? (text == null ? null : utf8.encode(text));
    if ((data?.length ?? 0) > maxMedia) {
      throw const Problem('Clipboard too large.');
    }
    final res = await _signal.post(
      data == null ? '/copy' : '/paste',
      token: _ticket,
      data: data,
      type: data == null && quickFiles
          ? 'files-v1'
          : media == null
          ? 'text'
          : 'media',
    );
    final content = await bounded(res, maxMedia);
    if (data != null || !_enabled) return null;
    final kind = res.headers.value('X-Kind');
    if (kind == 'files' && quickFiles) {
      return FileOffer(jsonDecode(utf8.decode(content)) as Json);
    }
    if (kind == 'text') return utf8.decode(content);
    if (kind == null) throw const Problem('Unknown clipboard format.');
    return Media(kind, content);
  }

  Future<bool> files(String op) async {
    if (!_enabled) return false;
    if (op == 'send') {
      final paths = await choosePeerFiles();
      if (paths == null || paths.isEmpty) return false;
      try {
        for (final path in paths) {
          if (!_enabled) return false;
          final file = File(path);
          final res = await _signal.post(
            '/send',
            token: _ticket,
            file: file,
            name: file.uri.pathSegments.last,
          );
          await bounded(res, 1024);
        }
      } finally {
        await discardImports(paths);
      }
    } else {
      final temp = stagedFiles
          ? await Directory.systemTemp.createTemp('receive-')
          : null;
      try {
        final folder = temp?.path ?? await peerDestination();
        if (folder == null || !_enabled) return false;
        final res = await _signal.post('/receive', token: _ticket);
        final name = utf8.decode(
          base64Url.decode(res.headers.value('X-Name') ?? ''),
        );
        if (!validRelativeName(name) || name.contains('/')) {
          throw const Problem('Invalid file name.');
        }
        final file = File('$folder/$name');
        await savePeerFile(file, res, res.contentLength, () => _enabled);
        await finishDownload(file.path);
      } finally {
        await temp?.delete(recursive: true);
      }
    }
    return true;
  }
}
