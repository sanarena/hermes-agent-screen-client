import 'dart:async';
import 'dart:io';

import 'clipboard_sync.dart';
import 'hermes.dart';
import 'peer_signal.dart';

/// Belongs to one authenticated desktop control call. Only revision notices
/// travel on the input channel. Read a payload once, after a change.
class PeerClipboard {
  PeerClipboard(
    this.active,
    this.busy,
    this.notify, {
    this.board = const ClipboardBoard(),
  });

  final bool Function() active, busy;
  final Future<void> Function(int) notify;
  final ClipboardBoard board;
  int _id = 0;
  Timer? _timer;
  int? _revision, _offered;
  bool _checking = false;

  void watch(int id) {
    if (id == _id) return;
    _timer?.cancel();
    _timer = null;
    _revision = _offered = null;
    _id = id;
    if (id <= 0 || !active()) return;
    unawaited(_check(id));
    _timer = Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => _check(id),
    );
  }

  Future<void> _check(int id) async {
    if (!active() || _checking || busy()) return;
    _checking = true;
    try {
      final current = await board.count();
      if (current == null || !active() || id != _id || busy()) return;
      if (_revision != null && current != _revision) {
        _offered = current;
        await notify(id);
      }
      if (_id == id && !busy()) _revision = current;
    } catch (_) {
      // Clipboard access may be restricted independently of screen control.
    } finally {
      _checking = false;
    }
  }

  Future<void> transfer(HttpRequest r) async {
    final out = r.response;
    final id = int.tryParse(r.headers.value('X-Subscription') ?? '');
    bool valid() => active() && _id > 0 && id == _id;
    if (!valid()) {
      out.statusCode = active() ? 409 : 403;
      return;
    }
    final count = await board.count();
    if (!valid() || count == null) {
      out.statusCode = 403;
      return;
    }
    if (r.uri.path == '/clipboard/read') {
      // A switch can race the periodic notification. Allow a fresh read
      // between polls, but never offer the baseline or our own last write.
      if (count != _offered && (_revision == null || count == _revision)) {
        return;
      }
      final item = await board.read(
        count,
        media: r.headers.value('X-Kind') != 'text',
      );
      if (!valid() || item == null) return;
      _revision = count;
      _offered = null;
      out.headers.set('X-Kind', item.kind);
      out.add(item.bytes);
    } else if (r.uri.path == '/clipboard/write') {
      final bytes = await bounded(r, maxMedia);
      final item = ClipboardItem.checked(r.headers.value('X-Kind'), bytes);
      if (!valid() || item == null) {
        out.statusCode = 403;
        return;
      }
      final updated = await board.replace(item, count, valid, viewer: false);
      if (valid() && updated != null) {
        _revision = updated;
        _offered = null;
      }
    }
  }
}
