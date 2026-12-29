import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'hermes.dart';
import 'direct.dart';
import 'ssh.dart';
import 'vnc_transport.dart';
import 'remote_keys.dart';
import 'rfb.dart';
import 'rdp.dart';
import 'peer_stream.dart';
import 'session_policy.dart';
import 'streaming.dart';
import 'cpu_load.dart';

// Keep the viewer capability on the connection that minted it. Never force
// release, nor silently reclaim control after another viewer takes over.
class Session {
  final Hermes api;
  final Future<Rpc> Function() gateway;
  final String profile;
  final void Function(Uint8List, int, int) onFrame;
  void Function(CursorShape?)? onCursor;
  final void Function() update;
  Session(
    this.api,
    this.gateway,
    this.profile,
    this.onFrame,
    this.update, {
    this.device,
  });
  final DirectDevice? device;
  VncConnection? _directSocket;
  DesktopTunnel? _tunnel;
  RemoteKeys get keys => RemoteKeys(
    appleClient: Platform.isMacOS || Platform.isIOS,
    macHost:
        device?.kind == DeviceKind.mac ||
        (rfb is Rfb && (rfb as Rfb).appleServer) ||
        (rfb is PeerStream && (rfb as PeerStream).macHost),
  );
  bool get viewOnly => active && rfb is PeerStream
      ? !(rfb as PeerStream).allowControl
      : device?.kind.viewOnly ?? false;
  bool get agentHandoff => device == null || device!.agentDesktop;
  bool get switchingObserver => !active && _directSocket?.claw != null;
  bool get localHandoff => _directSocket?.agentZero?.coordinated == false;
  bool _directControl = false;
  bool _observerControl = false;

  final meter = StreamMeter()..mode = StreamMode.saved(null);
  final _hostCpu = CpuLoad();
  bool _checkingCpu = false, _noCpu = false;
  final _hostCheck = Stopwatch();
  void sampleLoad(int localLimit) {
    meter.localLimit = localLimit;
    if (_hostCheck.elapsed.inSeconds > 14) {
      _hostCpu.reset();
      meter.hostLimit = 60;
    }
    if (!_visible ||
        !active ||
        ended ||
        device != null ||
        api.plugin != 'agent-screens' ||
        _noCpu ||
        _checkingCpu ||
        (meter.fps == 0 && meter.hostLimit == 60) ||
        (_hostCheck.isRunning && _hostCheck.elapsed.inSeconds < 3)) {
      return;
    }
    _hostCheck
      ..reset()
      ..start();
    _checkingCpu = true;
    unawaited(_sampleHost());
  }

  Future<void> _sampleHost() async {
    try {
      final data = await api.request('/api/plugins/agent-screens/cpu');
      if (ended || !_visible) return;
      final busy = data['busy'], total = data['total'];
      if (busy is int && total is int && busy >= 0 && busy <= total) {
        _hostCpu.counters(busy, total);
        meter.hostLimit = _hostCpu.limit;
      } else {
        _noCpu = true;
        meter.hostLimit = 60;
      }
    } catch (e) {
      if (e is Problem && e.code == 404) _noCpu = true;
      _hostCpu.reset();
      meter.hostLimit = 60;
    } finally {
      _checkingCpu = false;
    }
  }

  String? notice;
  bool other = false;
  late final focus = FocusPolicy(
    release: _away,
    resume: _resume,
    changed: () {
      _changed();
      unawaited(_takeIfReady());
    },
  );
  String get status => !active
      ? (failure == null ? 'Connecting' : 'Offline')
      : control
      ? 'Control'
      : other
      ? 'In use'
      : focus.waiting
      ? 'Away'
      : 'Watch';
  Json get target => {
    'profile': profile,
    'viewer_id': viewer,
    'display': display.replaceFirst(':', ''),
  };
  // The plugin can resume atomically. If the original hand-back instead
  // used the stock gateway, it must be paired with a gateway return.
  bool _gatewayReturn = false;
  (String, String, String, int)? _interruptedReturn;
  Future<int?> _away() async {
    if (!canSend) return null;
    if (device?.agentDesktop == true) {
      await _setDirect(false);
      return active && !ended && !control && !other ? _serial : null;
    }
    final serial = _serial;
    final previous = _epoch;
    bool valid() => serial == _serial && !ended;
    busy = true;
    _gatewayReturn = false;
    _changed();
    try {
      try {
        final result = await api
            .request(
              '/api/plugins/agent-screens/away',
              body: {...target, 'epoch': previous},
            )
            .timeout(const Duration(seconds: 4));
        if (!valid()) return null;
        _lease(result['lease']);
      } catch (_) {
        if (!valid()) return null;
        // A lease event can beat the HTTP response. Never release a later
        // lease or discard a hand-back that was already confirmed.
        if (control && _epoch == previous) {
          final result = await _rpc!.call('display.lease.release', profile, {
            'viewer_id': viewer,
          });
          if (!valid()) return null;
          _gatewayReturn = true;
          _lease(result['lease']);
        }
      }
      if (!control && !other && _epoch == previous + 1) return _epoch;
    } catch (_) {
      if (valid()) notice = 'Could not confirm hand-back.';
    } finally {
      if (valid()) {
        busy = false;
        _changed();
      }
    }
    return null;
  }

  Future<void>? _resuming;
  Future<void> _resume(int epoch) => _resuming = _reclaim(epoch);
  Future<void> _reclaim(int epoch) async {
    if (device?.agentDesktop == true) {
      if (epoch == _serial &&
          active &&
          !ended &&
          !control &&
          !other &&
          !busy &&
          !_manualRelease &&
          focus.focused &&
          focus.seconds > 0) {
        await _setDirect(true, resume: true);
      }
      return;
    }
    final serial = _serial;
    bool valid() => serial == _serial && !ended && active;
    bool eligible() =>
        valid() &&
        !other &&
        !control &&
        _epoch == epoch &&
        !_manualRelease &&
        focus.seconds > 0;
    if (!eligible() || busy || !focus.focused) return;
    busy = true;
    _changed();
    try {
      for (int attempt = 0; attempt < 2 && eligible(); attempt++) {
        try {
          if (_gatewayReturn || attempt > 0) {
            if (!await _refreshLease(serial) || !eligible()) return;
          }
          if (!focus.focused) {
            focus.deferReturn(epoch);
            return;
          }
          final result = _gatewayReturn
              ? await _rpc!.call('display.lease.acquire', profile, {
                  'viewer_id': viewer,
                })
              : await api.request(
                  '/api/plugins/agent-screens/resume',
                  body: {...target, 'epoch': epoch},
                );
          if (valid()) _lease(result['lease']);
          return;
        } catch (e) {
          // A denied return is final. A transient failure gets one status
          // check and retry, never a forced takeover.
          if (!eligible()) return;
          if (attempt > 0 ||
              (e is Problem && e.code != null && e.code! < 500)) {
            notice = 'Still watching. Use Take over to resume.';
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    } finally {
      if (valid()) {
        busy = false;
        _changed();
        unawaited(_takeIfReady());
      }
    }
  }

  bool _manualRelease = false;
  void releaseAll() {
    _interruptedReturn = null;
    _manualRelease = true;
    focus.cancel();
    _wantsControl = false;
    _changed();
  }

  bool _wantsControl = false;
  bool _checking = false;

  /// A deliberate Connect is different from selecting a switcher thumbnail.
  /// It also applies to an existing Watch window or a pending connection.
  void requestControl() {
    if (ended || viewOnly) return;
    _interruptedReturn = null;
    _manualRelease = false;
    if (canSend) return;
    _wantsControl = true;
    focus.cancel();
    if (!active && failure != null) {
      unawaited(connect(start: true));
    } else {
      unawaited(_takeIfReady());
    }
  }

  void foreground(bool value) {
    focus.focus(value);
    if (device?.peer == true && _peerPending) {
      _retryTimer?.cancel();
      _retryTimer = null;
      if (value) _retryPeer();
      return;
    }
    if (!value) return;
    unawaited(_takeIfReady());
    if (!active && _retryTimer != null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      unawaited(connect(automatic: false));
    }
  }

  Future<bool> _refreshLease(int serial) async {
    final snapshot = await _rpc!.call('display.status', profile);
    if (ended || serial != _serial || !active) return false;
    if (snapshot['profile_key'] != profileKey ||
        snapshot['display'] != display) {
      throw const Problem('Screen changed.');
    }
    _lease(snapshot['lease']);
    return true;
  }

  Future<void> _takeIfReady() async {
    final serial = _serial;
    bool pending() =>
        serial == _serial &&
        active &&
        !ended &&
        _wantsControl &&
        !_manualRelease &&
        focus.focused &&
        !busy;
    if (!pending() || _checking) return;
    if (device != null) {
      await setControl(true);
      return;
    }
    _checking = true;
    try {
      // Keep the intent until a live status check completes *while focused*.
      // Repeated window activation events share this one check.
      if (!await _refreshLease(serial) || !pending()) return;
      if (!control && !other) await setControl(true);
    } catch (_) {
      if (serial != _serial || ended) return;
      if (focus.focused) {
        _wantsControl = false;
        notice = 'Could not take control.';
        _changed();
      }
    } finally {
      if (serial == _serial) _checking = false;
    }
  }

  Timer? _retryTimer;
  bool _peerPending = false;
  String? _resumeId;

  void _retryPeer() {
    if (ended || !_peerPending || !_visible || !focus.focused) return;
    _peerPending = false;
    unawaited(_connect(automatic: false, recovering: true));
  }

  void _queuePeer() {
    _peerPending = true;
    failure = null;
    state = 'Reconnecting…';
    _changed();
    if (!_visible || !focus.focused || ended) return;
    const delays = [350, 800, 1600, 3200, 5000];
    _retryTimer = Timer(Duration(milliseconds: delays[_retries]), () {
      _retryTimer = null;
      _retryPeer();
    });
  }

  bool _transient(Object error) =>
      error is SocketException ||
      error is TimeoutException ||
      error is WebSocketException ||
      error is HttpException ||
      error is Problem && [409, 502, 504].contains(error.code);

  PeerStream createPeer(
    void Function(Uint8List, int, int) render,
    String? resumeId,
  ) => PeerStream(device!, render, resumeId: resumeId);
  String state = 'Connecting…', viewer = '', display = '', profileKey = '';
  String? failure;
  bool active = false, control = false, ended = false, busy = false;
  int _epoch = -1, _serial = 0, _retries = 0;
  Rpc? _rpc;
  WebSocket? _ws;
  DesktopStream? rfb;
  Timer? _timer;
  Future<void>? _changing;
  bool _visible = true;
  set visible(bool value) {
    _visible = value;
    rfb?.visible = value;
  }

  bool get canSend => active && control && !busy && !ended;
  void _changed() {
    if (!ended && _manualRelease && canSend) {
      _manualRelease = false;
      unawaited(
        setControl(false).catchError((_) {
          notice = 'Hand-back failed.';
          _changed();
        }),
      );
    }
    if (!ended) update();
  }

  void _lease(Json data) {
    final epoch = data['epoch'] as int;
    if (epoch < _epoch) return;
    _epoch = epoch;
    final previous = control;
    control =
        data['holder'] == 'human' &&
        data['viewer_hash'] == digest(viewer).substring(0, 12);
    other = data['holder'] == 'human' && !control;
    if (control || other) _wantsControl = false;
    if (focus.waiting && epoch != focus.pendingEpoch) focus.cancel();
    focus.ownership(control, other: other);
    if (active && previous != control) rfb?.localPointer(control);
    _changed();
  }

  Future<void> _receive(
    int serial, [
    Stream<dynamic>? source,
    void Function(List<int>)? send,
  ]) async {
    bool valid() => !ended && serial == _serial;
    final first = Completer<void>();
    void render(Uint8List rgba, int w, int h) {
      if (!valid()) return;
      onFrame(rgba, w, h);
      if (!first.isCompleted) first.complete();
    }

    final stream = rfb = device?.peer == true
        ? createPeer(render, _resumeId)
        : device?.kind == DeviceKind.rdp
        ? RdpStream(device!, render, endpoint: _tunnel?.endpoint)
        : Rfb(
            source!,
            (bytes) {
              if (valid()) send!(bytes);
            },
            render,
            vencryptUser: device?.address.scheme == 'vencrypt'
                ? device!.username
                : null,
          );
    stream.phoneBroadcast = viewOnly;
    stream.meter = meter;
    stream.onCursor = (cursor) {
      if (valid() && identical(stream, rfb)) onCursor?.call(cursor);
    };
    stream.visible = _visible;
    unawaited(
      stream
          .run(
            password:
                device?.agentDesktop == true ||
                    device?.kind == DeviceKind.proxmox
                ? _directSocket?.observerPassword
                : device?.password,
          )
          .catchError((Object error) {
            if (valid() && !first.isCompleted) {
              first.completeError(
                device != null && error is Problem
                    ? error
                    : const Problem(
                        'Screen stream ended before the first frame.',
                      ),
              );
            }
          })
          .whenComplete(() {
            if (valid() && active) {
              unawaited(
                _lost(
                  serial,
                  evicted:
                      _ws?.closeCode == 4000 ||
                      _directSocket?.closeCode?.call() == 4000,
                ),
              );
            }
          }),
    );
    await first.future.timeout(
      Duration(seconds: viewOnly || device?.peer == true ? 70 : 24),
    );
    if (!valid()) return;
    active = true;
    if (control) stream.localPointer(true);
    _retries = 0;
  }

  Future<void> connect({bool start = false, bool automatic = true}) {
    _resumeId = null;
    if (device?.peer == true) _retries = 0;
    _peerPending = false;
    return _connect(start: start, automatic: automatic);
  }

  Future<void> _connect({
    bool start = false,
    required bool automatic,
    bool recovering = false,
    bool returningControl = false,
  }) async {
    if (ended) return;
    if (recovering) _retries++;
    _retryTimer?.cancel();
    _retryTimer = null;
    final serial = ++_serial;
    bool valid() => !ended && serial == _serial;
    failure = null;
    if (automatic && !_manualRelease) _wantsControl = true;
    active = false;
    control = false;
    state = recovering
        ? 'Reconnecting…'
        : start && device == null
        ? 'Starting screen…'
        : 'Connecting…';
    _changed();
    try {
      final direct = device;
      if (direct != null) {
        display = direct.kind.label;
        if (direct.via != null && direct.kind == DeviceKind.rdp) {
          final tunnel = await DesktopTunnel.open(
            direct.gateway,
            direct.address,
          );
          if (!valid()) {
            await tunnel.close();
            return;
          }
          _tunnel = tunnel;
        }
        if (direct.peer || direct.kind == DeviceKind.rdp) {
          await _receive(serial);
        } else {
          final take = !_manualRelease && (_wantsControl || _directControl);
          final socket = await VncConnection.open(
            direct,
            control: take,
            existingGateway: _directSocket?.claw,
          );
          if (!valid()) {
            socket.destroy();
            return;
          }
          _directSocket = socket;
          _observerControl = take;

          await _receive(serial, socket.stream, socket.add);
        }
        if (!valid()) return;
        if (returningControl &&
            !_manualRelease &&
            !_wantsControl &&
            (!focus.focused || focus.seconds == 0)) {
          // A quick switch away or a settings change overtook the response.
          await _setDirect(false);
          if (!ended && active && !control && !_manualRelease) {
            focus.deferReturn(_serial);
          }
          return;
        }
        final take =
            !viewOnly && !_manualRelease && (_wantsControl || _directControl);
        _wantsControl = false;
        await _setDirect(take);
        return;
      }
      final rpc = await gateway();
      if (!valid()) return;
      if (rpc != _rpc) {
        viewer = '';
        _interruptedReturn = null;
      }
      _rpc = rpc;
      rpc.losses[this] = () {
        if (valid()) unawaited(_lost(serial));
      };
      if (start) {
        final status = await rpc.call('display.status', profile);
        if (!valid()) return;
        if (status['running'] != true) {
          if (status['blocker'] != null) throw Problem(status['blocker']);
          if (status['installed'] != true) {
            throw const Problem(
              'Agent Screen is not installed for this profile.',
            );
          }
          await rpc.call('display.start', profile);
        }
      }
      if (!valid()) return;
      final info = await rpc.call('display.observe', profile, {
        if (viewer.isNotEmpty) 'viewer_id': viewer,
      });
      if (!valid()) return;
      if (info['profile'] != profile) {
        throw const Problem('Hermes returned a different profile.');
      }
      viewer = info['viewer_id'];
      profileKey = info['profile_key'];
      display = info['display'] ?? '';
      _epoch = -1;
      _lease(info['lease']);
      rpc.events[this] = (type, payload) {
        if (valid() &&
            payload['profile_key'] == profileKey &&
            type == 'display.lease') {
          _lease(payload['lease']);
        }
      };
      state = 'Opening display…';
      _changed();
      final ws = await api.socket('/api/display/ws', {
        'display_ticket': info['ticket'],
      });
      if (!valid()) {
        ws.close();
        return;
      }
      _ws = ws;
      await _receive(serial, ws, (bytes) {
        if (ws.readyState == WebSocket.open) ws.add(bytes);
      });
      if (!valid()) return;
      final returning = _interruptedReturn;
      _interruptedReturn = null;
      if (returning == (viewer, profileKey, display, _epoch) &&
          !_wantsControl &&
          !_manualRelease &&
          !control &&
          !other) {
        focus.deferReturn(_epoch);
      }
      _changed();
      await _takeIfReady();
      if (!valid()) return;
      _timer = Timer.periodic(const Duration(seconds: 8), (_) async {
        if (busy || !valid()) return;
        try {
          final ping = Stopwatch()..start();
          final data = await rpc.call('display.status', profile);
          meter.latency = ping.elapsedMilliseconds;
          if (valid() && data['profile_key'] == profileKey) {
            _lease(data['lease']);
          }
        } catch (_) {
          if (valid()) unawaited(_lost(serial));
        }
      });
    } catch (e) {
      if (!valid()) return;
      final stream = rfb;
      final interrupted = stream is PeerStream && stream.recoverable;
      if (stream is PeerStream) {
        _resumeId = stream.resumeId ?? _resumeId;
        if (recovering && e is TimeoutException) stream.interrupt();
      }
      if (device != null) ++_serial;
      _disconnect();
      if (device != null) {
        if (device!.peer &&
            (recovering || interrupted) &&
            _retries < 5 &&
            _transient(e) &&
            _resumeId != '') {
          _queuePeer();
          return;
        }
        failure = e is TimeoutException
            ? 'The device took too long to respond.'
            : explain(e);
        active = false;
        _changed();
        return;
      }
      if ((e is SocketException ||
          e is TimeoutException ||
          e is WebSocketException ||
          (e is Problem &&
              (e.code != null && e.code! >= 500 ||
                  _retries > 0 && e.code == null) &&
              _retries < 5))) {
        await _lost(serial);
      } else {
        failure = explain(e);
        active = false;
        _changed();
      }
    }
  }

  Future<void> _lost(int serial, {bool evicted = false}) async {
    if (ended || serial != _serial) return;
    final next = ++_serial;
    if (evicted || device?.agentDesktop == true) {
      // A new connection cannot prove who has had control in the meantime.
      _directControl = false;
      _wantsControl = false;
      _interruptedReturn = null;
    } else if (active && focus.waiting && !_gatewayReturn) {
      // Only a plugin-verified return may survive a display stream reconnect.
      _interruptedReturn = (viewer, profileKey, display, focus.pendingEpoch!);
    }
    final previous = rfb;
    _disconnect();
    active = false;
    control = false;
    if (previous is PeerStream && previous.recoverable) {
      _resumeId = previous.resumeId;
      _queuePeer();
      return;
    }
    if (device?.peer == true) {
      failure = 'The host ended the session. Check that hosting is still on.';
      _changed();
      return;
    }
    if (viewOnly) {
      failure = 'Broadcast ended. Open a new invitation on the iPhone and update its password.';
      _changed();
      return;
    }
    state = evicted
        ? 'Control moved. Reopening in watch mode…'
        : 'Reconnecting…';
    _changed();
    _retries++;
    _retryTimer = Timer(
      Duration(
        milliseconds: (350 * (1 << (_retries - 1).clamp(0, 5))).clamp(
          350,
          10000,
        ),
      ),
      () {
        _retryTimer = null;
        if (!ended && _serial == next) unawaited(connect(automatic: false));
      },
    );
  }

  void _disconnect({bool switchingObserver = false}) {
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!switchingObserver) focus.cancel();
    focus.ownership(false);
    _checking = false;
    busy = false;
    _timer?.cancel();
    _rpc?.losses.remove(this);
    _rpc?.events.remove(this);
    if (switchingObserver) {
      _directSocket!.claw!.stopObserving();
    } else {
      _directSocket?.destroy();
      _directSocket = null;
    }
    unawaited(_tunnel?.close());
    _tunnel = null;
    _ws?.close();
    rfb?.close();
    rfb = null;
    onCursor?.call(null);
  }

  // Automatic mode changes must preserve FocusPolicy's pending return.
  // Manual changes always invalidate it via setControl.
  Future<void> _setDirect(bool take, {bool resume = false}) async {
    if (device!.openclaw && take != _observerControl) {
      // Only a new Gateway observer can change the server-side input grant.
      _directControl = take;
      ++_serial;
      _disconnect(switchingObserver: true);
      await _connect(automatic: false, returningControl: resume);
      return;
    }
    final lease = _directSocket?.agentZero;
    if (lease != null && take != control) {
      final serial = _serial;
      bool valid() => !ended && serial == _serial;
      busy = true;
      _changed();
      lease.onLost = () {
        if (!valid()) return;
        _wantsControl = false;
        focus.cancel();
        notice = 'Agent Zero control ended. Take over to reconnect.';
        _applyDirect(false);
      };
      try {
        if (take) {
          final granted = await lease.take(resume: resume);
          if (!valid()) return;
          if (!granted) {
            notice = 'Another viewer took control. Staying in Watch.';
            take = false;
          } else if (_manualRelease ||
              (resume && (!focus.focused || focus.seconds == 0))) {
            await lease.release();
            take = false;
            if (valid() && !_manualRelease && resume) focus.deferReturn(serial);
          } else if (lease.coordinated == false && !resume) {
            notice = 'Local control only. Install the Agent Zero hand-back extension to pause desktop commands.';
          }
        } else {
          await lease.release();
        }
      } catch (_) {
        if (!valid()) return;
        take = false;
        focus.cancel();
        notice = 'Could not confirm Agent Zero control. Check the SSH helper.';
      }
      if (!valid()) return;
      busy = false;
    }
    _applyDirect(take);
    if (_wantsControl) unawaited(_takeIfReady());
  }

  void _applyDirect(bool take) {
    control = _directControl = take && !viewOnly;
    if (device!.agentDesktop) focus.ownership(control);
    rfb?.localPointer(control);
    final stream = rfb;
    if (control && stream != null) {
      unawaited(
        _directSocket?.earlyClipboard?.call((text) {
          if (!canSend || !identical(stream, rfb)) return;
          (stream.onClipboard ?? stream.onClipboardChange)?.call(text);
        }),
      );
    }
    _changed();
  }

  Future<void> setControl(bool take) async {
    _manualRelease = false;
    focus.cancel();
    _wantsControl = false;
    if (busy || ended || !active) return;
    if (device != null) return _setDirect(take);
    busy = true;
    _changed();
    final serial = _serial;
    final rpc = _rpc!;
    final id = viewer;
    final changing = _changing = () async {
      final res = await rpc.call(
        'display.lease.${take ? 'acquire' : 'release'}',
        profile,
        {'viewer_id': id},
      );
      if (serial == _serial) _lease(res['lease']);
      if (take && serial != _serial && !rpc.closed) {
        await rpc.call('display.lease.release', profile, {'viewer_id': id});
      }
    }();
    try {
      await changing;
    } finally {
      if (serial == _serial) {
        busy = false;
        _changing = null;
        _changed();
        unawaited(_takeIfReady());
      }
    }
  }

  Future<Object?> transfer(
    String? text, {
    Uint8List? media,
    bool rich = false,
  }) async {
    if (!canSend) throw const Problem('Take control first.');
    if (device != null) {
      final stream = rfb!;
      if (stream is PeerStream) return stream.transfer(text, media);
      if (media != null) {
        throw const Problem('This device supports text clipboard only.');
      }
      if (text != null) {
        if (stream is RdpStream) {
          await stream.preparePaste(text);
        } else {
          stream.sendClipboard(text);
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (canSend && identical(rfb, stream)) {
          stream.chord(118, [keys.primary]);
        }
        return null;
      }
      if (stream is Rfb && stream.appleClipboard) {
        final value = await stream.copyAppleText(keys.primary);
        if (!canSend || !identical(stream, rfb)) {
          throw const Problem('Control has changed.');
        }
        return value;
      }
      final response = Completer<String>();
      stream.onClipboard = (value) {
        if (!response.isCompleted && canSend && identical(rfb, stream)) {
          response.complete(value);
        }
      };
      try {
        if (stream is RdpStream) stream.requestCopy(true);
        stream.chord(99, [keys.primary]);
        return await response.future.timeout(
          const Duration(seconds: 3),
          onTimeout: () => throw Problem(
            stream is Rfb && stream.appleServer
                ? 'This Mac did not offer pasteboard sharing. Use WebRTC for clipboard access.'
                : 'No text received. Check clipboard sharing on the device.',
          ),
        );
      } finally {
        if (stream is RdpStream) stream.requestCopy(false);
        stream.onClipboard = null;
      }
    }
    final id = viewer;
    final result = await _rpc!.call('display.status', profile);
    if (ended ||
        id != viewer ||
        result['profile_key'] != profileKey ||
        result['display'] != display) {
      throw const Problem('Screen changed.');
    }
    _lease(result['lease']);
    if (!canSend) throw const Problem('Control has changed.');
    final answer = await api.clipboard(
      profile,
      display,
      viewer,
      text,
      media: media,
      rich: rich,
    );
    if (ended || id != viewer || !canSend) {
      throw const Problem('Control has changed.');
    }
    return answer;
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _finish();
  Future<void> _finish() async {
    ended = true;
    focus.dispose();
    final stream = rfb;
    _disconnect();
    // A Mac viewer owns its Flutter engine. Let the native worker release
    // its socket before that engine goes away.
    if (stream is PeerStream) {
      await stream.stopped.timeout(
        const Duration(seconds: 3),
        onTimeout: () {},
      );
    }
    if (stream is RdpStream) {
      await stream.stopped.timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    }
    try {
      await _changing;
      await _resuming;
    } catch (_) {}
    final rpc = _rpc;
    if (rpc != null && !rpc.closed && viewer.isNotEmpty) {
      await rpc
          .call('display.lease.release', profile, {'viewer_id': viewer})
          .timeout(const Duration(seconds: 4));
    }
  }
}
