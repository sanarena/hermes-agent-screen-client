import 'dart:async';

/// The OS owns the contents. Share just its revision with the other screens
/// that were already connected when the user copied the item.
class ClipboardSwitch {
  ClipboardSwitch({this.notifyWindows});
  final Future<void> Function(int?)? notifyWindows;
  static final _tabs = <ClipboardSwitch>{};
  static ClipboardSwitch? _source;
  // Check for a just-copied item during the tap. Never block navigation
  // on a network request. Hidden screens have no active listener.
  void Function()? beforeSwitch;
  static void prepare() {
    for (final screen in _tabs) {
      screen.beforeSwitch?.call();
    }
  }

  bool _connected = false;
  int? _pending;

  bool get connected => _connected;
  set connected(bool value) {
    if (_connected == value) return;
    _connected = value;
    _pending = null;
    if (value) {
      _tabs.add(this);
    } else {
      _tabs.remove(this);
      if (_source == this) {
        _source = null;
        for (final other in _tabs) {
          other.receive(null);
        }
        _notify(null);
      }
    }
  }

  void _notify(int? revision) {
    // Each macOS window has a separate Flutter engine.
    unawaited(notifyWindows?.call(revision).catchError((_) {}));
  }

  void publish(int revision) {
    if (!_connected) return;
    _source = this;
    _pending = null;
    for (final other in _tabs) {
      if (other != this) other.receive(revision);
    }
    _notify(revision);
  }

  void receive(int? revision) {
    if (_connected) _pending = revision;
  }

  bool pending(int revision) => _connected && _pending == revision;

  void consume(int revision) {
    if (_pending == revision) _pending = null;
  }
}
