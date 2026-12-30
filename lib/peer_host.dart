import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'mac_host_plan.dart';
import 'relay.dart';
import 'peer_clipboard.dart';
import 'peer_files.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hermes.dart';
import 'library.dart';
import 'peer_signal.dart';
import 'peer_recovery.dart';
import 'peer_desktop.dart';
import 'processor.dart';
import 'transfers.dart' show fileBridge, validRelativeName;

bool get phoneHost => Platform.isAndroid || Platform.isIOS;
bool get canHostDesktop =>
    phoneHost || Platform.isMacOS || Platform.isLinux || Platform.isWindows;
String get hostTitle => phoneHost
    ? 'Share this phone'
    : Platform.isMacOS
    ? 'Host this Mac'
    : 'Host this computer';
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
  HttpServer? _server, _remote;
  RelayHost? _relay;
  bool get online => _relay?.online ?? false;
  bool get remoteEnabled => _relay != null;
  bool permanently = true;
  FileApproval? approveFiles;
  bool get fileClipboard => _preferences?.getBool('host.fileClipboard') == true;
  Future<void> setFileClipboard(bool value) async {
    if (connected != null || busy || phoneHost) return;
    if (await _preferences?.setBool('host.fileClipboard', value) != true) {
      throw const Problem('Unable to save file clipboard preference.');
    }
    _update();
  }

  final _once = <String, String>{};
  bool _renewing = false;
  bool get renewing => _renewing;
  int _epoch = 0;
  MediaStream? _phone;
  static const _projection = MethodChannel('dev.hermesscreens/projection');
  Future<void> _releasePhone() async {
    final stream = _phone;
    _phone = null;
    try {
      if (stream != null) {
        for (final t in stream.getTracks()) {
          t.onEnded = null;
          await t.stop();
        }
        await stream.dispose();
      }
    } finally {
      if (Platform.isAndroid) {
        _projection.setMethodCallHandler(null);
        await _projection.invokeMethod<void>('stop').catchError((_) {});
      }
    }
  }

  bool _androidTyping = false;

  Future<void> _startPhone(bool control) async {
    if (Platform.isAndroid) {
      if (control &&
          await hostPlatform.invokeMethod<bool>('androidAccess') != true) {
        throw const Problem(
          'Enable ScreenRobin remote control in Accessibility or turn off remote control to share view-only.',
        );
      }
      _androidTyping =
          control &&
          await hostPlatform.invokeMethod<bool>('androidTyping') == true;
      if (!await Helper.requestCapturePermission(fullScreenOnly: control)) {
        throw const Problem('Screen sharing was cancelled.');
      }
      _projection.setMethodCallHandler((c) async {
        if (c.method == 'stop') stop();
      });
      await _projection
          .invokeMethod<void>('start', control)
          .timeout(const Duration(seconds: 6));
    }
    final stream = _phone = await navigator.mediaDevices.getDisplayMedia({
      'video': true,
      'audio': false,
    });
    stream.getVideoTracks().single.onEnded = stop;
  }

  _HostCall? _call;
  final _return = PeerReturn();
  String? code, notice;
  int _failures = 0;
  Timer? _expiry;
  DateTime? expires;
  bool _disposed = false, _busy = false, _writing = false;
  bool get busy => _busy || _preparing;
  bool get running => _server != null;
  String? get connected => _call?.name;
  bool get streaming => _call?.streaming ?? false;
  bool get allowControl => _control;
  bool _control = false;
  bool _native = false;
  String? _source, _displayLabel;
  String? get selectedDisplay => running ? _source : _plan?.source;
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

  Timer? _addressesTimer;
  List<String> _endpoints = const [];
  List<String> get endpoints => _endpoints;
  String get endpoint => _endpoints.firstOrNull ?? 'All networks';
  int _addressRevision = 0;

  Future<void> _refreshAddresses() async {
    final server = _server;
    if (server == null) return;
    final revision = ++_addressRevision;
    try {
      final interfaces = await NetworkInterface.list(includeLinkLocal: true);
      if (server != _server || revision != _addressRevision) return;
      final next = <String>{
        for (final network in interfaces)
          for (final ip in network.addresses)
            if (privateNetwork(ip) &&
                (!ip.isLinkLocal || ip.type == InternetAddressType.IPv4) &&
                (server.address.type == InternetAddressType.IPv6 ||
                    ip.type == InternetAddressType.IPv4))
              Uri(host: ip.address, port: server.port).authority,
      }.toList()..sort();
      if (!listEquals(next, _endpoints)) {
        if (!Platform.isMacOS) _relay?.networkChanged();
        _endpoints = next;
        _update();
      }
    } on SocketException {
      // The wildcard socket stays live while interfaces are being replaced.
    }
  }

  String get pin => _identity!.pin;
  Map<String, String> get devices => Map.unmodifiable({..._trusted, ..._once});
  void _update() {
    _publishStatus();
    if (!_disposed) notifyListeners();
  }

  SharedPreferences? _preferences;
  MacHostPlan? _plan;
  void rememberHosting(bool enabled) {
    if (!running || _preferences == null) return;
    _savePlan(
      enabled && _source != portalDisplay
          ? MacHostPlan(
              _control,
              remoteEnabled,
              permanently,
              source: _source,
              label: _displayLabel,
              keepReady: captureReady,
            )
          : null,
    );
    _update();
  }

  MacHostPlan? get savedHost => _plan;
  Timer? _retry;
  bool _paused = false;
  bool get waiting => _plan != null && !running;

  // Keep the library's channel alive during sleep to receive wake notifications.
  String get _planKey => _useDisplay ? MacHostPlan.displayKey : MacHostPlan.key;
  bool _useDisplay = false;
  void initializeDesktop(SharedPreferences preferences, {bool? display}) {
    _useDisplay = display ?? pcDesktop;
    _preferences = preferences;
    _plan = MacHostPlan.read(
      preferences.getString(_planKey),
      display: _useDisplay,
    );
    _native = true;
    hostPlatform.setMethodCallHandler(_nativeEvent);
    unawaited(_resumeDesktop());
  }

  void _savePlan(MacHostPlan? plan) {
    final prefs = _preferences;
    if (prefs == null) return;
    _plan = plan;
    final write = plan == null
        ? prefs.remove(_planKey)
        : prefs.setString(_planKey, plan.encode());
    unawaited(
      write.catchError((_) => false).then((ok) {
        if (!ok && !_disposed && identical(_plan, plan)) {
          notice = 'Could not save your hosting preference. Check it before quitting.';
          _update();
        }
      }),
    );
  }

  void _retryDesktop(String reason) {
    if (!waiting || _paused || _disposed) return;
    notice = reason;
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 5), _resumeDesktop);
    _update();
  }

  Future<void> _resumeDesktop() async {
    final plan = _plan;
    final epoch = _epoch;
    bool current() =>
        !_disposed &&
        !_paused &&
        waiting &&
        epoch == _epoch &&
        identical(plan, _plan);
    if (plan == null || !current()) return;
    if (busy) return _retryDesktop('Waiting to resume hosting…');
    try {
      if (_useDisplay && plan.source == portalDisplay) {
        throw const Problem('Start hosting again to choose a display.');
      }
      final ready = await hostPlatform.invokeMethod<bool>('hostingAvailable');
      if (!current()) return;
      if (ready != true) {
        return _retryDesktop('Waiting for this computer to unlock.');
      }
      permanently = plan.permanent;
      await start(
        control: plan.control,
        remote: plan.remote,
        source: plan.source,
        restoring: true,
        keepReady: plan.keepReady,
      );
    } on SocketException {
      if (identical(plan, _plan)) {
        _retryDesktop('Waiting for the network or port $peerPort.');
      }
    } catch (e) {
      if (!waiting || _disposed || _paused || !identical(plan, _plan)) return;
      notice = e is Problem
          ? e.message
          : _useDisplay
          ? 'Hosting paused. Check secure storage and desktop access.'
          : 'Hosting paused. Check Keychain and Screen Recording access.';
      _update();
    }
  }

  Future<void> networkChanged() async {
    if (!running) return;
    _relay?.networkChanged();
    await _refreshAddresses();
  }

  Future<void> _nativeEvent(MethodCall call) async {
    if (_disposed) return;
    if (call.method == 'cursorShape') {
      if (call.arguments case [final String id, final Uint8List packet]) {
        _call?.cursorShape(id, packet);
      }
    } else if (call.method == 'captureEnded') {
      if (_ready != null && call.arguments == _ready!.id) {
        stop();
        notice = 'Screen capture ended. Start hosting again to share.';
        _update();
      } else if (call.arguments == _call?.pointerStream) {
        _call?.finish();
      }
    } else if (call.method == 'networkChanged') {
      await networkChanged();
    } else if (call.method == 'pauseHosting') {
      _paused = true;
      _shutdown();
    } else if (call.method == 'resumeHosting') {
      _paused = false;
      await _resumeDesktop();
    } else if (call.method == 'stop') {
      stop();
      if (_source == portalDisplay) {
        notice = 'Wayland sharing ended. Check your desktop permissions and PipeWire, then start hosting again.';
        _update();
      }
    }
  }

  Future<void> start({
    required bool control,
    String? source,
    bool remote = true,
    bool remember = false,
    bool keepReady = false,
    bool restoring = false,
  }) async {
    if (!canHostDesktop) throw const Problem('Hosting is unavailable.');
    if (running || busy || _disposed) return;
    final epoch = ++_epoch;
    _retry?.cancel();
    _busy = true;
    final portal = Platform.isLinux && source == portalDisplay;
    notice = null;
    _update();
    try {
      if (phoneHost) {
        if (!Platform.isAndroid) control = false;
      } else if (!Platform.isMacOS) {
        final displays = await hostDisplays();
        if (restoring && _plan?.matches(displays) != true) {
          throw const Problem(
            'The saved display changed. Stop hosting and choose your display again.',
          );
        }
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
        _displayLabel = displays[source];
      } else {
        final access = await hostPlatform.invokeMapMethod<String, bool>(
          restoring ? 'checkHostAccess' : 'authorize',
          control,
        );
        if (access?['screen'] != true) {
          throw const Problem(
            'Allow Screen Recording for ScreenRobin in System Settings, then reopen the app.',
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
      if (_disposed || epoch != _epoch) return;
      if (phoneHost) {
        final before = _epoch;
        await _startPhone(control);
        if (_epoch != before) return;
      }
      if (_disposed || epoch != _epoch) return;
      _native = !phoneHost;
      await _listen(InternetAddress.anyIPv6, peerPort, control);
      if (!running) return;
      if (_native) hostPlatform.setMethodCallHandler(_nativeEvent);
      if (keepReady && Platform.isMacOS) await setKeepReady(true);
      if (!running || epoch != _epoch) return;
      if (remote) await _startRelay();
      if (!running || epoch != _epoch) return;
      if (!restoring) {
        rememberHosting(remember);
        invite();
      }
    } catch (_) {
      if (running && epoch == _epoch) _shutdown();
      rethrow;
    } finally {
      if (phoneHost && !running) await _releasePhone();
      if (portal && !running) {
        await hostPlatform
            .invokeMethod<void>('cancelPortal')
            .catchError((_) {});
      }
      _busy = false;
      _update();
    }
  }

  // A single, explicitly approved display capture belongs to the host.
  // Viewers borrow it only after authentication. Stop/lock always releases it.
  MediaStream? _ready;
  bool _preparing = false;
  bool get captureReady => _ready != null;

  Future<void> setKeepReady(bool enable) async {
    if (!Platform.isMacOS ||
        !running ||
        _call != null ||
        _preparing ||
        enable == captureReady) {
      return;
    }
    final epoch = _epoch;
    _preparing = true;
    _update();
    try {
      if (enable) {
        final stream = await _HostCall._pointerCapture();
        if (stream == null) {
          throw const Problem(
            'Keep capture ready requires macOS 13 or later and Screen Recording permission.',
          );
        }
        try {
          if (!running || _epoch != epoch) return;
          await _HostCall._idle(stream, true);
          if (!running || _epoch != epoch) return;
          _ready = stream;
          stream.getVideoTracks().single.onEnded = () {
            if (identical(_ready, stream)) stop();
          };
        } finally {
          if (_ready != stream) await _HostCall._stop(stream);
        }
      } else {
        await _releaseReady();
      }
      if (_plan != null && _epoch == epoch && running) rememberHosting(true);
    } finally {
      _preparing = false;
      _update();
    }
  }

  Future<void> _releaseReady() async {
    final stream = _ready;
    _ready = null;
    if (stream != null) await _HostCall._stop(stream).catchError((_) {});
  }

  @visibleForTesting
  Future<int> bindTest(
    PeerIdentity identity, {
    bool control = false,
    bool remote = false,
    bool allInterfaces = false,
  }) async {
    _identity = identity;
    await _listen(
      allInterfaces ? InternetAddress.anyIPv6 : InternetAddress.loopbackIPv4,
      0,
      control,
    );
    if (remote) await _startRelay();
    invite();
    return _server!.port;
  }

  Future<void> _listen(InternetAddress address, int port, bool control) async {
    final epoch = _epoch;
    Future<HttpServer> bind(InternetAddress ip) => HttpServer.bindSecure(
      ip,
      port,
      _identity!.context,
      backlog: 8,
      v6Only: false,
    );
    late final HttpServer server;
    try {
      server = await bind(address);
    } on SocketException {
      if (address != InternetAddress.anyIPv6) rethrow;
      // Some kernels have IPv6 disabled.
      server = await bind(InternetAddress.anyIPv4);
    }
    if (_disposed || epoch != _epoch) {
      await server.close(force: true);
      return;
    }
    _control = control;
    _server = server;
    server.idleTimeout = const Duration(seconds: 15);
    server.listen((request) => _handle(request, server), onError: (_) {});
    if (address.isLoopback) {
      _endpoints = ['${address.address}:${server.port}'];
    } else {
      _addressesTimer = Timer.periodic(
        const Duration(seconds: 8),
        (_) => _refreshAddresses(),
      );
      unawaited(_refreshAddresses());
    }
    _update();
  }

  Future<void> _startRelay() async {
    final server = _server!;
    final local = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      _identity!.context,
      backlog: 8,
    );
    if (server != _server) {
      await local.close(force: true);
      return;
    }
    _remote = local;
    local.idleTimeout = const Duration(seconds: 15);
    local.listen((r) => _handle(r, server, relayed: true), onError: (_) {});
    final relay = _relay = RelayHost(
      _identity!.key,
      pin,
      local.address,
      local.port,
      _update,
      () => _call?.media,
    );
    unawaited(relay.start());
  }

  void invite() {
    if (!running || connected != null) return;
    code = newPairCode();
    _failures = 0;
    _expiry?.cancel();
    const lifetime = Duration(minutes: 10);
    expires = DateTime.now().add(lifetime);
    _expiry = Timer(lifetime, cancelInvite);
    _relay?.publish(code);
    _update();
  }

  void cancelInvite() {
    code = null;
    expires = null;
    _expiry?.cancel();
    _relay?.publish(null);
    _update();
  }

  Future<void> renew({bool? permanent}) async {
    if (!running || _renewing) return;
    final server = _server;
    _renewing = true;
    ++_epoch;
    cancelInvite();
    disconnect();
    _trusted.clear();
    _once.clear();
    try {
      await _save();
      if (server != _server) return;
      permanently = permanent ?? permanently;
      if (_plan != null) rememberHosting(true);
      invite();
    } catch (_) {
      stop();
      notice = 'Could not revoke saved pairings. Check secure storage before hosting again.';
    } finally {
      _renewing = false;
      _update();
    }
  }

  Future<void> _pending = Future.value();
  Future<void> _save() {
    final contents = jsonEncode(_trusted);
    final write = _pending.then(
      (_) => Server.storage.write(key: _devicesKey, value: contents),
    );
    _pending = write.catchError((_) {});
    return write;
  }

  Future<void> revoke(String id) async {
    if (_call?.id == id) disconnect();
    _once.remove(id);
    _trusted.remove(id);
    _update();
    await _save();
  }

  void disconnect([String? reason]) {
    _return.clear();
    _detach(reason, notify: true);
  }

  void _detach(String? reason, {bool notify = false}) {
    final call = _call;
    _call = null;
    if (call != null) unawaited(call.close(notify: notify));
    notice = reason;
    _update();
  }

  void stop() {
    if (_plan != null) _savePlan(null);
    _shutdown();
  }

  void _shutdown() {
    _retry?.cancel();
    _addressesTimer?.cancel();
    _endpoints = const [];
    final server = _server;
    _server = null;
    ++_epoch;
    _relay?.close();
    _relay = null;
    unawaited(_remote?.close(force: true));
    _remote = null;
    _once.clear();
    unawaited(_releaseReady());
    if (phoneHost) unawaited(_releasePhone());

    _control = false;
    cancelInvite();
    disconnect();
    unawaited(server?.close(force: true));
    if (_native && (_preferences == null || _disposed)) {
      hostPlatform.setMethodCallHandler(null);
      _native = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _shutdown();
    super.dispose();
  }

  Future<void> _handle(
    HttpRequest r,
    HttpServer server, {
    bool relayed = false,
  }) async {
    final out = r.response;
    out.headers.set('Cache-Control', 'no-store');
    void deny(int status) {
      out.statusCode = status;
    }

    final generation = _epoch;
    bool current() =>
        generation == _epoch && server == _server && !_disposed && !_renewing;
    try {
      final ip = localPeerAddress(r.connectionInfo?.remoteAddress);
      if (!current() ||
          ip == null ||
          !(relayed || server.address.isLoopback
              ? ip.isLoopback
              : ip.isLoopback || privateNetwork(ip)) ||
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
          final name = '$os · ${relayed ? "Remote" : ip.address}';
          if (permanently) {
            _trusted[id] = name;
            await _save();
          } else {
            _once[id] = name;
            Timer(const Duration(minutes: 10), () {
              if (_once.remove(id) != null) _update();
            });
          }
          if (current()) {
            out.write(jsonEncode({'token': token, 'permanent': permanently}));
          }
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
        if (!devices.containsKey(id)) return deny(401);
        if (_call != null || _preparing) return deny(409);
        final data =
            jsonDecode(utf8.decode(await bounded(r, maxSignal))) as Json;
        if (!current() || !devices.containsKey(id)) return deny(401);
        if (_call != null || _preparing) return deny(409);
        final resume = data['resume'];
        if (resume != null &&
            (resume is! String ||
                !_trusted.containsKey(id) ||
                !_return.accepts(id, resume))) {
          return deny(410);
        }
        final sdp = data['sdp'] as String;
        if (!sdp.contains('m=video ') ||
            sdp.contains('m=audio ') ||
            !sdp.contains('a=recvonly') ||
            !sdp.contains('m=application ')) {
          return deny(400);
        }
        final marker = _trusted.containsKey(id)
            ? (resume as String? ?? peerSecret())
            : '';
        _return.remember(id, marker);
        late final _HostCall call;
        call = _HostCall(
          id,
          devices[id]!,
          _control,
          _control && !phoneHost && _trusted.containsKey(id) && fileClipboard,
          approveFiles,
          () {
            if (_call == call) _detach('Viewer disconnected.');
          },
          () {
            if (_call == call) disconnect('Viewer disconnected.');
          },
          _update,
        );
        _once.remove(id);
        _call = call;
        notice = null;
        cancelInvite();
        try {
          final answer = await call
              .answer(
                sdp,
                _source,
                separateCursor: data['cursorShape'] == 1,
                compact: data['compact'] == true,
                phone: _phone,
                ready: _ready,
                relayed: relayed,
                address: server.address,
              )
              .timeout(Duration(seconds: Platform.isMacOS ? 50 : 18));
          if (!current() || _call != call) return deny(403);
          out.write(
            jsonEncode({
              'sdp': relayed ? RelayMedia.withoutCandidates(answer) : answer,
              if (call.media != null) 'media': call.media!.key,
              'session': call.ticket,
              'resume': marker,
              'control': call.control,
              if (call.control || phoneHost && approveFiles != null)
                'fileBatches': 1,
              if (call.quickFiles) 'fileClipboard': true,
              if (call.pointerStream != null) 'cursorShape': 1,
              if (Platform.isMacOS && call.control) 'touchDrag': true,
              'platform': Platform.operatingSystem,
              if (Platform.isAndroid) 'typing': _androidTyping,
              if (!phoneHost && call.control) 'clipboardSync': true,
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
      final files = path.startsWith('/files/');
      if (call == null ||
          digest(call.ticket) != id ||
          !(files ? call.filesActive : call.active)) {
        return deny(403);
      }
      if (phoneHost && !files) return deny(403);
      if (path == '/files/cancel') {
        if (!call.fileTransfers.cancelRequest(r)) return deny(410);
        return;
      }
      if (call.transferring || !files && call.fileTransfers.busy) {
        return deny(409);
      }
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
  final bool control, quickFiles;
  final FileApproval? approveFiles;
  bool get filesActive =>
      phoneHost ? approveFiles != null && !closed && streaming : active;
  late final fileTransfers = HostFiles(
    () => filesActive,
    _choose,
    quick: quickFiles,
    mobile: phoneHost,
    approve: approveFiles,
  );
  final VoidCallback end, finish, changed;
  bool streaming = false;
  _HostCall(
    this.id,
    this.name,
    this.control,
    this.quickFiles,
    this.approveFiles,
    this.end,
    this.finish,
    this.changed,
  );
  RelayMedia? media;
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
    required bool separateCursor,
    required bool compact,
    required bool relayed,
    required InternetAddress address,
    MediaStream? phone,
    MediaStream? ready,
  }) async {
    _deadline = Timer(Duration(seconds: Platform.isMacOS ? 60 : 30), end);
    final peer = await newPeer();
    if (closed) {
      await peer.close();
      await peer.dispose();
      throw StateError('closed');
    }
    _peer = peer;
    bool interrupted = false;
    peer.onConnectionState = (state) {
      if (closed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _deadline?.cancel();
        if (interrupted) {
          interrupted = false;
          unawaited(
            _input?.send(RTCDataChannelMessage('["ready"]')).catchError((_) {}),
          );
        }
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        interrupted = true;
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
              finish();
            case 'interrupted':
              end();
            case 'ping':
              // Updating the visible sharing indicator also gives a static
              // mobile screen a fresh frame after the decoder is ready.
              if (!streaming) {
                streaming = true;
                if (Platform.isAndroid) {
                  // Also refreshes a static display when the app is backgrounded.
                  unawaited(
                    hostPlatform
                        .invokeMethod<void>('viewerConnected', control)
                        .catchError((_) {}),
                  );
                }
                changed();
              }
              if (data.length == 2 && data[1] is int) {
                unawaited(
                  channel
                      .send(
                        RTCDataChannelMessage(jsonEncode(['pong', data[1]])),
                      )
                      .catchError((_) {}),
                );
              }
            case 'monitor'
                when !phoneHost && data.length == 2 && data[1] is int:
              _clipboard.watch(active ? data[1] as int : 0);
            case 'rate':
              _requested = (data[1] as int).clamp(1, 60);
              unawaited(_pace());
            case 'enable':
              if (control && data[1] == true) {
                if (Platform.isAndroid && !_enabled) {
                  unawaited(
                    hostPlatform.invokeMethod<void>('typing').catchError((_) {
                      end();
                    }),
                  );
                }
                if (!_enabled) {
                  _enabled = true;
                  _cursorMode(true);
                }
              } else {
                _release();
              }
            case 'navigate' || 'text' when Platform.isAndroid:
            case 'drag' when Platform.isMacOS:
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
    if (relayed) {
      media = RelayMedia(
        onDisconnect: () {
          if (!closed) end();
        },
      );
      offer = RelayMedia.withoutCandidates(offer);
    }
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
    if (ready != null) {
      _borrowed = ready;
      await _idle(ready, false);
      if (closed) throw StateError('closed');
    }
    final local = ready == null && separateCursor && control && Platform.isMacOS
        ? await _pointerCapture()
        : null;
    if (closed) {
      if (local != null) await _stop(local);
      throw StateError('closed');
    }
    final stream =
        phone ??
        ready ??
        local ??
        await navigator.mediaDevices.getDisplayMedia({
          'audio': false,
          'video': {
            if (source != null) 'deviceId': {'exact': source},
            'cursor': 'always',
            'mandatory': {'frameRate': 60.0},
          },
        });
    if (closed) {
      if (phone == null && ready == null) await _stop(stream);
      throw StateError('closed');
    }
    if (phone == null && ready == null) _capture = stream;
    if (separateCursor && control) pointerStream = (local ?? ready)?.id;
    final track = stream.getVideoTracks().single;
    if (_capture != null) track.onEnded = finish;
    _sender = await peer.addTrack(track, stream);
    if (closed) throw StateError('closed');
    final answer = await localDescription(
      peer,
      await peer.createAnswer(const {}),
    );
    if (closed) throw StateError('closed');
    if (media case final m?) {
      await m.prepare(answer, address);
      if (closed) throw StateError('closed');
      final mid = RegExp(
        r'^a=mid:(\S+)',
        multiLine: true,
      ).firstMatch(offer)?[1];
      if (mid == null) throw const Problem('Invalid media offer.');
      await peer.addCandidate(RTCIceCandidate(m.candidate, mid, 0));
      if (closed) throw StateError('closed');
    }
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

  late final _clipboard = PeerClipboard(
    () => active && !_choosing,
    () => transferring || fileTransfers.busy,
    (id) async {
      await _input?.send(RTCDataChannelMessage(jsonEncode(['clipboard', id])));
    },
  );

  String? pointerStream;

  MediaStream? _borrowed;
  static Future<void> _idle(MediaStream stream, bool idle) =>
      hostPlatform.invokeMethod<void>('idleCapture', [stream.id, idle]);

  static Future<MediaStream?> _pointerCapture() async {
    final stream = await createLocalMediaStream('desktop');
    try {
      if (await hostPlatform.invokeMethod<bool>(
            'startPointerCapture',
            stream.id,
          ) ==
          true) {
        // flutter_webrtc registers a track added by the native capturer
        // only when refreshing the stream. getTracks() is a cached snapshot.
        // ignore: deprecated_member_use
        await stream.getMediaTracks();
        if (stream.getVideoTracks().length == 1) {
          return stream;
        }
      }
    } on MissingPluginException {
      // Retain the standard display capturer on older plugin builds.
    } catch (_) {
      await _stop(stream);
      throw const Problem('Screen capture was stopped or denied on the Mac.');
    }
    await _stop(stream);
    return null;
  }

  Timer? _retryCursor;
  void cursorShape(String id, Uint8List packet) {
    if (!active || pointerStream != id) return;
    _retryCursor?.cancel();
    final channel = _input;
    if (channel == null) return;
    // Keep only the latest shape on congested links. Don't queue a long
    // animation in front of pongs, clipboard notifications or hand-back.
    if ((channel.bufferedAmount ?? 0) > 16384) {
      _retryCursor = Timer(
        const Duration(milliseconds: 60),
        () => cursorShape(id, packet),
      );
      return;
    }
    unawaited(
      channel.send(RTCDataChannelMessage.fromBinary(packet)).catchError((_) {
        if (active) end();
      }),
    );
  }

  void _cursorMode(bool enabled) {
    _retryCursor?.cancel();
    if (pointerStream case final id?) {
      unawaited(
        hostPlatform
            .invokeMethod<void>('controlPointer', [id, enabled])
            .catchError((_) {
              if (!closed) end();
            }),
      );
    }
  }

  void _release() {
    if (_enabled) _cursorMode(false);
    if (!phoneHost || closed) fileTransfers.cancel();
    _enabled = false;
    _clipboard.watch(0);
    if (control) {
      unawaited(hostPlatform.invokeMethod<void>('release').catchError((_) {}));
    }
  }

  static Future<void> _stop(MediaStream stream) async {
    if (Platform.isMacOS) {
      await hostPlatform
          .invokeMethod<void>('stopPointerCapture', stream.id)
          .catchError((_) {});
    }
    for (final t in stream.getTracks()) {
      await t.stop();
    }
    await stream.dispose();
  }

  Future<void> close({bool notify = false}) async {
    if (closed) return;
    closed = true;
    if (notify) {
      unawaited(
        _input?.send(RTCDataChannelMessage('["ended"]')).catchError((_) {}),
      );
    }
    media?.close();
    _deadline?.cancel();
    _throttle?.cancel();
    _release();
    if (_borrowed case final stream?) {
      _borrowed = null;
      unawaited(_idle(stream, true).catchError((_) {}));
    }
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
      if (!phoneHost || control) {
        await hostPlatform.invokeMethod<void>('release');
      }
      if (!filesActive) throw const Problem('Transfer stopped.');
      return await pick();
    } finally {
      _choosing = false;
    }
  }

  Future<void> transfer(HttpRequest r) async {
    final out = r.response;
    final path = r.uri.path;
    if (path.startsWith('/files/')) {
      await fileTransfers.handle(r);
    } else if (path == '/clipboard/read' || path == '/clipboard/write') {
      await _clipboard.transfer(r);
    } else if (path == '/paste') {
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
        if (quickFiles && r.headers.value('X-Kind') == 'files-v1') {
          final paths = await FileClipboard.read();
          if (!active) break;
          if (paths != null) {
            await fileTransfers.offerCopy(out, paths);
            return;
          }
        }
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
