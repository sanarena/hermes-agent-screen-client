import 'dart:async';

/// WebRTC may stay "connected" after iOS suspended its sockets. A fresh
/// round trip checks the actual input path, even on a static desktop.
class PeerLiveness {
  PeerLiveness(this.ping, this.lost);
  final void Function(int) ping;
  final void Function() lost;
  final _clock = Stopwatch()..start();
  Timer? _deadline, _returnWindow;
  bool _visible = true, _closed = false, _responsive = false;
  int _serial = 0, _sent = 0;
  bool get returning => !_visible || _returnWindow?.isActive == true;

  void visibility(bool visible, {bool ready = true}) {
    if (_closed || visible == _visible) return;
    _visible = visible;
    _deadline?.cancel();
    _deadline = null;
    _returnWindow?.cancel();
    _sent = 0;
    if (visible) {
      _returnWindow = Timer(const Duration(seconds: 12), () {});
      if (ready) probe();
    }
  }

  void disconnected() {
    if (_closed || !_visible) return;
    _arm();
  }

  void _arm() {
    _deadline ??= Timer(const Duration(seconds: 5), () {
      if (!_closed && _visible) lost();
    });
  }

  void probe() {
    if (_closed || !_visible || (_sent != 0 && _deadline != null)) return;
    _sent = ++_serial;
    _clock
      ..reset()
      ..start();
    // Old hosts without a ping response must not be dropped on a timer.
    if (_responsive || returning) _arm();
    ping(_sent);
  }

  int? pong(Object? id) {
    if (_closed || !_visible || _sent == 0 || id != _sent) return null;
    _responsive = true;
    _deadline?.cancel();
    _deadline = null;
    _sent = 0;
    return _clock.elapsedMilliseconds;
  }

  void close() {
    _closed = true;
    _deadline?.cancel();
    _returnWindow?.cancel();
    _clock.stop();
  }
}

/// A recovery ID only identifies an interruption. The host still authenticates
/// the pairing, and refuses a return after Disconnect, revoke or a newer call.
class PeerReturn {
  (String, String)? _last;
  void remember(String device, String id) => _last = (device, id);
  bool accepts(String device, String id) =>
      id.isNotEmpty && _last == (device, id);
  void clear() => _last = null;
}
