import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'hermes.dart';
import 'rfb.dart';

// Keep the viewer capability on the connection that minted it. Never force
// release, nor silently reclaim control after another viewer takes over.
class Session {
  final Hermes api;
  final Future<Rpc> Function() gateway;
  final String profile;
  final void Function(Uint8List, int, int) onFrame;
  final void Function() update;
  Session(this.api, this.gateway, this.profile, this.onFrame, this.update);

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
    if (active && previous != control) rfb?.localPointer(control);
    _changed();
  }

  Future<void> connect({bool start = false, bool automatic = true}) async {
    if (ended) return;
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
      if (take && _epoch == info['lease']['epoch']) await setControl(true);
      if (!valid()) return;
      _timer = Timer.periodic(const Duration(seconds: 8), (_) async {
        if (busy || !valid()) return;
        try {
          final data = await rpc.call('display.status', profile);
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
      if (_retries > 0 && _retries < 3) {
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
    await Future<void>.delayed(Duration(milliseconds: 350 * _retries));
    if (!ended && _serial == next) await connect(automatic: false);
  }

  void _disconnect() {
    _timer?.cancel();
    _rpc?.losses.remove(this);
    _rpc?.events.remove(this);
    _ws?.close();
    rfb?.close();
    rfb = null;
  }

  Future<void> setControl(bool take) async {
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
    _disconnect();
    try {
      await _changing;
    } catch (_) {}
    final rpc = _rpc;
    if (rpc != null && !rpc.closed && viewer.isNotEmpty) {
      await rpc
          .call('display.lease.release', profile, {'viewer_id': viewer})
          .timeout(const Duration(seconds: 4));
    }
  }
}
