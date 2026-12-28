import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'hermes.dart';
import 'rfb.dart';
import 'session_policy.dart';
import 'streaming.dart';

// Keep the viewer capability on the connection that minted it. Never force
// release, nor silently reclaim control after another viewer takes over.
class Session {
  final Hermes api;
  final Future<Rpc> Function() gateway;
  final String profile;
  final void Function(Uint8List, int, int) onFrame;
  void Function(CursorShape?)? onCursor;
  final void Function() update;
  Session(this.api, this.gateway, this.profile, this.onFrame, this.update);

  final meter = StreamMeter();
  String? notice;
  bool other = false;
  late final focus = FocusPolicy(
    release: _away,
    resume: _resume,
    changed: _changed,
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
  Future<int?> _away() async {
    if (!canSend) return null;
    final serial = _serial;
    final previous = _epoch;
    busy = true;
    _changed();
    try {
      final result = await api
          .request(
            '/api/plugins/agent-screens/away',
            body: {...target, 'epoch': previous},
          )
          .timeout(const Duration(seconds: 4));
      if (serial != _serial || ended) return null;
      _lease(result['lease']);
      if (!control && !other && _epoch == previous + 1) return _epoch;
    } catch (_) {
      if (serial == _serial && !ended && control) {
        try {
          final result = await _rpc!.call('display.lease.release', profile, {
            'viewer_id': viewer,
          });
          if (serial == _serial && !ended) _lease(result['lease']);
        } catch (_) {
          notice = 'Could not confirm hand-back.';
        }
      }
    } finally {
      busy = false;
      _changed();
    }
    return null;
  }

  Future<void>? _resuming;
  Future<void> _resume(int epoch) => _resuming = _reclaim(epoch);
  Future<void> _reclaim(int epoch) async {
    if (!active ||
        ended ||
        busy ||
        other ||
        control ||
        _epoch != epoch ||
        !focus.focused) {
      return;
    }
    final serial = _serial;
    busy = true;
    _changed();
    try {
      final result = await api.request(
        '/api/plugins/agent-screens/resume',
        body: {...target, 'epoch': epoch},
      );
      if (serial == _serial && !ended) _lease(result['lease']);
    } catch (_) {
      if (serial == _serial && !ended) {
        notice = 'Still watching. Use Take over to resume.';
      }
    } finally {
      busy = false;
      _changed();
    }
  }

  bool _manualRelease = false;
  void releaseAll() {
    _manualRelease = true;
    focus.cancel();
    _wantsControl = false;

    _changed();
  }

  bool _wantsControl = false;
  void foreground(bool value) {
    focus.focus(value);
    if (value && active && _wantsControl && !other && !control && !busy) {
      _wantsControl = false;
      unawaited(_initialTake());
    }
    if (value && !active && _retryTimer != null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      unawaited(connect(automatic: false));
    }
  }

  Future<void> _initialTake() async {
    final serial = _serial;
    try {
      final snapshot = await _rpc!.call('display.status', profile);
      if (ended || serial != _serial || !active) return;
      _lease(snapshot['lease']);
      if (!_manualRelease && !control && !other && focus.focused) {
        await setControl(true);
      }
    } catch (_) {
      notice = 'Could not take control.';
      _changed();
    }
  }

  Timer? _retryTimer;
  String state = 'Connecting…', viewer = '', display = '', profileKey = '';
  String? failure;
  bool active = false, control = false, ended = false, busy = false;
  int _epoch = -1, _serial = 0, _retries = 0;
  Rpc? _rpc;
  WebSocket? _ws;
  Rfb? rfb;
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
    if (other) _wantsControl = false;
    focus.ownership(control, other: other);
    if (active && previous != control) rfb?.localPointer(control);
    _changed();
  }

  Future<void> connect({bool start = false, bool automatic = true}) async {
    if (ended) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    final serial = ++_serial;
    bool valid() => !ended && serial == _serial;
    failure = null;
    active = false;
    control = false;
    state = start ? 'Starting screen…' : 'Connecting…';
    _changed();
    try {
      final rpc = await gateway();
      if (!valid()) return;
      if (rpc != _rpc) viewer = '';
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
      final take = automatic && info['lease']['holder'] == 'agent';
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
      final first = Completer<void>();
      final stream = rfb = Rfb(
        ws,
        (bytes) {
          if (valid() && ws.readyState == WebSocket.open) ws.add(bytes);
        },
        (rgba, w, h) {
          if (!valid()) return;
          onFrame(rgba, w, h);
          if (!first.isCompleted) first.complete();
        },
      );
      stream.meter = meter;
      stream.onCursor = (cursor) {
        if (valid() && identical(stream, rfb)) onCursor?.call(cursor);
      };
      stream.visible = _visible;
      unawaited(
        stream
            .run()
            .catchError((Object _) {
              if (valid() && !first.isCompleted) {
                first.completeError(
                  const Problem('Screen stream ended before the first frame.'),
                );
              }
            })
            .whenComplete(() {
              if (valid() && active) {
                unawaited(_lost(serial, evicted: ws.closeCode == 4000));
              }
            }),
      );
      await first.future.timeout(const Duration(seconds: 24));
      if (!valid()) return;
      active = true;
      if (control) stream.localPointer(true);
      _retries = 0;
      _changed();
      if (!_manualRelease && take && _epoch == info['lease']['epoch']) {
        if (focus.focused) {
          await _initialTake();
        } else {
          _wantsControl = true;
        }
      }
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
      _disconnect();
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
    _disconnect();
    active = false;
    control = false;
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

  void _disconnect() {
    _retryTimer?.cancel();
    _retryTimer = null;
    focus.cancel();
    focus.ownership(false);
    _wantsControl = false;
    _timer?.cancel();
    _rpc?.losses.remove(this);
    _rpc?.events.remove(this);
    _ws?.close();
    rfb?.close();
    rfb = null;
    onCursor?.call(null);
  }

  Future<void> setControl(bool take) async {
    _manualRelease = false;
    focus.cancel();
    _wantsControl = false;
    if (busy || ended || !active) return;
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
      busy = false;
      _changing = null;
      _changed();
    }
  }

  Future<Object?> transfer(
    String? text, {
    Uint8List? media,
    bool rich = false,
  }) async {
    if (!canSend) throw const Problem('Take control first.');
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
    _disconnect();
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
