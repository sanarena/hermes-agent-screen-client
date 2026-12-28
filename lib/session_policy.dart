import 'dart:async';

/// A manual hand-back or another viewer always cancels automatic return.
/// An in-flight release is allowed to finish before handling a quick return.
class FocusPolicy {
  FocusPolicy({
    required this.release,
    required this.resume,
    required this.changed,
  });
  final Future<int?> Function() release;
  final Future<void> Function(int) resume;
  final void Function() changed;
  bool focused = true, controlled = false, busy = false, closed = false;
  int seconds = 20, _generation = 0;
  int? _returned;
  Timer? _timer;
  bool get waiting => _returned != null;
  int? get pendingEpoch => _returned;
  void configure(int delay) {
    if (seconds == delay) return;
    seconds = delay;
    _timer?.cancel();
    if (delay == 0) cancel();
    _plan();
  }

  void focus(bool active) {
    if (focused == active) return;
    focused = active;
    _plan();
  }

  void ownership(bool mine, {bool other = false}) {
    controlled = mine;
    if (other) cancel();
    _plan();
  }

  void cancel() {
    _generation++;
    _timer?.cancel();
    _returned = null;
  }

  void _plan() {
    if (closed || busy || seconds == 0) return;
    if (focused || !controlled) _timer?.cancel();
    if (!focused && controlled && _timer?.isActive != true) {
      _timer = Timer(Duration(seconds: seconds), () => unawaited(giveBack()));
    }
    if (focused && _returned != null && !controlled) unawaited(_return());
  }

  Future<void> giveBack() async {
    if (closed || busy || !controlled || focused || seconds == 0) return;
    _timer?.cancel();
    busy = true;
    final generation = _generation;
    try {
      final epoch = await release();
      if (generation == _generation && seconds > 0 && !closed) {
        _returned = epoch;
      }
    } finally {
      busy = false;
      if (!closed) {
        changed();
        _plan();
      }
    }
  }

  // A transient stream interruption or a second focus change can defer
  // a pending return. The session verifies the viewer and epoch first.
  void deferReturn(int epoch) {
    if (closed || seconds == 0 || controlled) return;
    _returned = epoch;
    _plan();
  }

  Future<void> _return() async {
    final epoch = _returned!;
    _returned = null;
    busy = true;
    try {
      await resume(epoch);
    } finally {
      busy = false;
      if (!closed) {
        changed();
        _plan();
      }
    }
  }

  void dispose() {
    closed = true;
    cancel();
  }
}
