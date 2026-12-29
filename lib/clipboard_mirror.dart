import 'dart:async';

import 'clipboard_sync.dart';
import 'clipboard_switch.dart';
import 'hermes.dart';
import 'peer_stream.dart';
import 'rdp.dart';
import 'rfb.dart';
import 'session.dart';

/// One owner per controlled screen. Never issue keystrokes while mirroring.
class ClipboardMirror {
  ClipboardMirror(
    this.session,
    this.enabled,
    this.unavailable, {
    this.board = const ClipboardBoard(),
    this.screens,
  });

  final Session session;
  final bool Function() enabled;
  final void Function() unavailable;
  final ClipboardBoard board;
  final ClipboardSwitch? screens;
  final _poll = Stopwatch();
  DesktopStream? _stream;
  int _epoch = 0;
  bool _busy = false, _pending = false;
  String? _incoming, _last;
  int? _revision;
  String _tag = '';
  int _failures = 0;

  void stop({bool keepLocal = false}) {
    _epoch++;
    screens?.beforeSwitch = null;
    if (session.device != null) _stream?.watchClipboard(null);
    _stream = null;
    _pending = false;
    _incoming = _last = null;
    _failures = 0;
    _tag = '';
    _poll.stop();
    if (!keepLocal) _revision = null;
  }

  Future<void> tick({bool switching = false}) async {
    final stream = session.rfb;
    bool active() =>
        session.canSend && enabled() && identical(stream, session.rfb);
    if (stream == null ||
        !active() ||
        stream is PeerStream && !stream.supportsSync) {
      if (_stream != null) stop();
      return;
    }
    if (_stream != null && !identical(stream, _stream)) stop();
    if (_busy) return;
    _busy = true;
    final epoch = _epoch;
    bool valid() => epoch == _epoch && active();
    final hermes = session.device == null;
    int? revision;
    bool readingRemote = false;
    try {
      if (_stream == null) {
        final sameWindow = await board.claim();
        if (!valid() || sameWindow == null) return;
        if (!sameWindow) _revision = null;
        _stream = stream;
        screens?.beforeSwitch = () {
          if (valid()) unawaited(tick(switching: true));
        };
        if (!hermes) {
          stream.watchClipboard((text) {
            if (!valid()) return;
            _incoming = text;
            _pending = true;
            unawaited(tick());
          });
        }
      }
      final count = revision = await board.count();
      if (!valid() || count == null) return;
      _revision ??= count;
      final switched = screens?.pending(count) == true;
      if (_revision != count || switched) {
        // A newer local copy takes precedence over a queued remote update.
        _pending = false;
        _incoming = null;
        final item = await board.read(count, media: stream is PeerStream);
        if (!valid() || (switched && !screens!.pending(count))) return;
        if (item == null || hermes && item.bytes.length > 262144) {
          _last = null;
        } else if (!item.isText || item.fingerprint != _last) {
          if (hermes) {
            final reply = await _workspace(item.text);
            if (!valid()) return;
            _tag = reply['tag'];
          } else if (stream is PeerStream) {
            await stream.syncClipboard(item);
          } else if (stream is RdpStream) {
            await stream.preparePaste(item.text);
          } else {
            stream.sendClipboard(item.text);
          }
          if (!valid()) return;
          _last = item.fingerprint;
          if (!switched) screens?.publish(count);
        }
        screens?.consume(count);
        _revision = count;
      } else {
        ClipboardItem? item;
        readingRemote = true;
        if (hermes) {
          if (!switching &&
              _poll.isRunning &&
              _poll.elapsedMilliseconds < 1000) {
            return;
          }
          _poll
            ..reset()
            ..start();
          final reply = await _workspace(null);
          if (!valid()) return;
          final String? text = reply['text'];
          if (_tag.isNotEmpty && text != null && text.isNotEmpty) {
            item = ClipboardItem.text(text);
          }
          _tag = reply['tag'];
        } else if (_pending || (switching && stream is PeerStream)) {
          final text = _incoming;
          _pending = false;
          _incoming = null;
          if (text != null && text.isNotEmpty) {
            item = ClipboardItem.text(text);
          } else if (stream is PeerStream) {
            item = await stream.syncClipboard(null);
          } else if (stream is Rfb && stream.appleClipboard && text == null) {
            item = ClipboardItem.text(await stream.copyAppleText(null));
          }
        } else {
          return;
        }
        if (!valid() || _pending) return;
        if (item != null &&
            item.bytes.isNotEmpty &&
            (!item.isText || item.fingerprint != _last)) {
          final updated = await board.replace(item, count, valid);
          if (valid() && updated != null) {
            _revision = updated;
            _last = item.fingerprint;
            screens?.publish(updated);
          }
        }
      }
      if (valid()) _failures = 0;
    } catch (error) {
      if (!valid()) return;
      if (hermes && error is Problem && error.code == 404) {
        stop();
        unavailable();
      } else if (++_failures <= 3 && error is Problem && error.code == 409) {
        if (readingRemote && stream is PeerStream) _pending = true;
      } else {
        // Do not repeatedly prompt for an inaccessible clipboard item.
        if (revision != null) screens?.consume(revision);
        _revision = revision ?? _revision;
        _last = null;
      }
    } finally {
      _busy = false;
    }
  }

  Future<Json> _workspace(String? text) => session.api.request(
    '/api/plugins/agent-screens/workspace',
    body: {
      ...session.target,
      'op': text == null ? 'clipboard' : 'publish',
      'token': _tag,
      'data': ?text,
    },
  );
}
