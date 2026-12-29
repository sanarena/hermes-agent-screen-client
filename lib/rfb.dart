import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'apple_pasteboard.dart';
import 'hermes.dart';
import 'direct.dart';
import 'streaming.dart';

/// Premultiplied RGBA in cursor pixels. The hotspot is the click location.
/// A zero-size cursor is deliberately hidden, distinct from no update yet.
class CursorShape {
  final int width, height, hotX, hotY;
  final Uint8List rgba;
  CursorShape(this.width, this.height, this.hotX, this.hotY, this.rgba);

  bool get hidden => width == 0 || height == 0;
  bool sameAs(CursorShape? other) {
    if (other == null ||
        width != other.width ||
        height != other.height ||
        hotX != other.hotX ||
        hotY != other.hotY) {
      return false;
    }
    for (var i = 0; i < rgba.length; i++) {
      if (rgba[i] != other.rgba[i]) return false;
    }
    return true;
  }
}

// Shared desktop surface and input contract for native protocols.
abstract class DesktopStream {
  DesktopStream(this.frame);
  final void Function(Uint8List, int, int) frame;
  void Function(CursorShape?)? onCursor;
  bool phoneBroadcast = false;
  Uint8List? jpeg;
  int width = 0, height = 0;
  late Uint32List pixels;
  StreamMeter? meter;
  void Function(String)? onClipboard;
  // A null value signals an available change requiring an explicit fetch.
  void Function(String?)? onClipboardChange;
  void watchClipboard(void Function(String?)? listener) {
    onClipboardChange = listener;
  }

  final changed = <int>{};
  static const tile = 256;
  static const columns = 256;
  void mark(int x, int y, int w, int h) {
    for (int row = y ~/ tile; row * tile < y + h; row++) {
      for (int col = x ~/ tile; col * tile < x + w; col++) {
        changed.add(row * columns + col);
      }
    }
  }

  set visible(bool value);
  void close();
  void localPointer(bool local);
  Future<void> run({String? password});
  void sendClipboard(String text);
  void pointer(int x, int y, int buttons);
  void key(int keysym, bool down);
  void chord(int code, List<int> modifiers);
  void typeKeys(Iterable<int> keys);
}

// RFB 3.8 inside Hermes' authenticated, single-use display socket.
// The TCP byte stream can be split anywhere across WebSocket frames.
class Rfb extends DesktopStream {
  final StreamIterator<dynamic> _stream;
  final void Function(List<int>) send;
  CursorShape? _shape;
  bool _local = false;
  bool _apple = false, _pasteboard = false;
  bool get appleServer => _apple;
  bool get appleClipboard => _pasteboard;
  int _copyId = 0;
  Completer<String>? _copy;
  bool _passive = false;
  Timer? _fallback;
  int? _fetching;
  bool? _afterCopy;

  /// Use the change signal when available. Copying an unchanged selection or
  /// reading an existing clipboard may not generate one, so also pull once.
  Future<String> copyAppleText(int? modifier) async {
    if (modifier != null && _copy != null && _passive) {
      _cancelCopy();
      await Future<void>.delayed(Duration.zero);
    }
    if (!_pasteboard || !_local || _closed) {
      throw const Problem('Take control first.');
    }
    if (_copy != null) throw const Problem('A copy is already in progress.');
    final response = _copy = Completer<String>();
    try {
      _passive = modifier == null;
      if (modifier == null) {
        _fetch();
      } else {
        chord(99, [modifier]);
        _fallback = Timer(const Duration(milliseconds: 280), _fetch);
      }
      return await response.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw const Problem(
          'The Mac did not return its clipboard. Check Screen Sharing permissions or connect using WebRTC.',
        ),
      );
    } finally {
      _fallback?.cancel();
      _copy = null;
      _fetching = null;
      final request = _afterCopy;
      _afterCopy = null;
      if (!_closed && request != null) {
        if (_visible) {
          _request(request);
        } else {
          _deferred = request;
        }
      }
    }
  }

  void _fetch() {
    if (_closed ||
        !_local ||
        _copy == null ||
        _copy!.isCompleted ||
        _fetching != null) {
      return;
    }
    _copyId = _copyId % 0xffffffff + 1;
    _fetching = _copyId;
    send(ApplePasteboard.fetch(_copyId));
  }

  void _cancelCopy() {
    final pending = _copy;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const Problem('Clipboard transfer cancelled.'));
    }
  }

  Future<void> _readPasteboard() async {
    final h = await _data(15);
    final id = h.getUint32(3), size = h.getUint32(7), length = h.getUint32(11);
    if (length > 100 * 1024 * 1024) {
      throw const FormatException('Invalid pasteboard length');
    }
    final response = _copy;
    bool expected() =>
        response != null &&
        !response.isCompleted &&
        _local &&
        !_closed &&
        id == _fetching &&
        h.getUint8(1) & 1 == 0;
    if (!expected() ||
        size > ApplePasteboard.maxArchive ||
        length > ApplePasteboard.maxArchive) {
      if (expected()) {
        response!.completeError(
          const Problem('The Mac clipboard is too large. Copy plain text.'),
        );
      }
      for (int left = length; left > 0; left -= 65536) {
        await _read(min(left, 65536));
      }
      return;
    }
    final packed = await _read(length);
    if (!expected()) return;
    try {
      final text = ApplePasteboard.read(packed, size);
      if (text == null) {
        throw const Problem('No plain text on the Mac clipboard.');
      }
      response!.complete(text);
    } on Problem catch (e) {
      response!.completeError(e);
    } catch (_) {
      response!.completeError(
        const Problem('Could not read the Mac clipboard.'),
      );
    }
  }

  final String? vencryptUser;
  Rfb(Stream<dynamic> stream, this.send, super.frame, {this.vencryptUser})
    : _stream = StreamIterator(stream);
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;
  final _inflated = _Inflated();
  late final _decoder = ZLibDecoder().startChunkedConversion(_inflated);
  bool _small = false;
  bool _closed = false;
  int rgb565(int n) {
    final r = (n >> 11) & 31, g = (n >> 5) & 63, b = n & 31;
    return 0xff000000 |
        ((r << 3) | (r >> 2)) |
        (((g << 2) | (g >> 4)) << 8) |
        (((b << 3) | (b >> 2)) << 16);
  }

  final _pacer = FramePacer();
  void _format(bool small) {
    _small = small;
    send(
      small
          ? [0, 0, 0, 0, 16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0]
          : [
              0,
              0,
              0,
              0,
              32,
              24,
              0,
              1,
              0,
              255,
              0,
              255,
              0,
              255,
              0,
              8,
              16,
              0,
              0,
              0,
            ],
    );
  }

  bool _visible = true;
  bool? _deferred;
  @override
  set visible(bool value) {
    _visible = value;
    if (value && _deferred != null && !_closed) {
      _request(_deferred!);
      _deferred = null;
    }
  }

  @override
  void close() {
    _closed = true;
    _cancelCopy();
    _pacer.wake();
    _stream.cancel();
  }

  Future<Uint8List> _read(int n) async {
    if (n < 0 || n > 67108864) throw const FormatException('RFB length');
    Uint8List? buffer;
    var filled = 0;
    while (filled < n) {
      if (_offset == _chunk.length) {
        if (!await _stream.moveNext()) {
          throw const Problem('Screen stream ended.');
        }
        final part = _stream.current;
        _chunk = part is Uint8List
            ? part
            : Uint8List.fromList(part as List<int>);
        meter?.received(_chunk.length);
        _offset = 0;
      }
      final take = min(n - filled, _chunk.length - _offset);
      final start = _offset;
      _offset += take;
      if (take == n) return Uint8List.sublistView(_chunk, start, start + n);
      buffer ??= Uint8List(n);
      buffer.setRange(filled, filled + take, _chunk, start);
      filled += take;
    }
    return buffer ?? Uint8List(0);
  }

  Future<ByteData> _data(int n) async => ByteData.sublistView(await _read(n));
  void _resize(int w, int h) {
    if (w * h == 0 || w * h > 12582912) {
      throw const Problem('Unsupported screen dimensions.');
    }
    changed.clear();
    width = w;
    height = h;
    // Phone frames go straight from a complete JPEG to a Flutter texture.
    // They never need the desktop pixel buffer or incremental tile tracking.
    jpeg = null;
    pixels = phoneBroadcast
        ? Uint32List(0)
        : (Uint32List(w * h)..fillRange(0, w * h, 0xff000000));
  }

  // Ask the server for cursor shape separately when controlling. This
  // avoids a framebuffer redraw and image upload on each pointer move.
  @override
  void localPointer(bool local) {
    if (phoneBroadcast) {
      // Tight, JPEG quality 8 and DesktopSize. The iOS broadcaster is
      // read-only and sends one complete JPEG per update.
      send([2, 0, 0, 3, 0, 0, 0, 7, 255, 255, 255, 232, 255, 255, 255, 33]);
      return;
    }
    if (_pasteboard && local != _local) {
      if (!local) _cancelCopy();
      send(ApplePasteboard.monitor(local));
    }
    _local = local;
    if (!local && _shape != null) {
      _shape = null;
      onCursor?.call(null);
    }
    send([
      2,
      0,
      0,
      local ? 6 : 4,
      0,
      0,
      0,
      16,
      0,
      0,
      0,
      1,
      255,
      255,
      255,
      33,
      if (local) ...[
        255, 255, 254, 198, // TigerVNC CursorWithAlpha (-314)
        255, 255, 255, 17, // Standard masked cursor (-239)
      ],
      0,
      0,
      0,
      0,
    ]);
  }

  Future<void> _cursor(int encoding, int x, int y, int w, int h) async {
    if (w > 1024 || h > 1024) throw const FormatException('Cursor size');
    final size = w * h;
    final Uint8List rgba;
    if (encoding == -314) {
      // Independent of the desktop's current color depth.
      final inner = (await _data(4)).getInt32(0);
      if (inner == 0) {
        rgba = Uint8List.fromList(await _read(size * 4));
      } else if (inner == 16) {
        final target = Uint32List(size);
        _tiles(0, 0, w, h, await _zrle(w, h), cursor: target);
        rgba = target.buffer.asUint8List();
      } else {
        throw const FormatException('Unsupported cursor encoding');
      }
    } else {
      final raw = await _data(size * (_small ? 2 : 4));
      final stride = (w + 7) ~/ 8;
      final mask = await _read(stride * h);
      final target = Uint32List(size);
      for (int row = 0; row < h; row++) {
        for (int col = 0; col < w; col++) {
          if (mask[row * stride + (col >> 3)] & (128 >> (col & 7)) == 0) {
            continue;
          }
          final i = row * w + col;
          target[i] = _small
              ? rgb565(raw.getUint16(i * 2, Endian.little))
              : raw.getUint32(i * 4, Endian.little) | 0xff000000;
        }
      }
      rgba = target.buffer.asUint8List();
    }
    if (!_local || _closed) return;
    final shape = size == 0
        ? CursorShape(0, 0, 0, 0, rgba)
        : CursorShape(w, h, min(x, w - 1), min(y, h - 1), rgba);
    if (shape.sameAs(_shape)) return;
    _shape = shape;
    onCursor?.call(shape);
  }

  void _request(bool incremental) {
    // Keep an ordered pasteboard reply ahead of the next desktop repaint.
    if (_fetching != null) {
      _afterCopy = incremental;
      return;
    }
    final small = !phoneBroadcast && (meter?.reduced ?? false);
    if (small != _small) {
      _format(small);
      if (!small) incremental = false;
    }

    send([
      3,
      incremental ? 1 : 0,
      0,
      0,
      0,
      0,
      width >> 8,
      width & 255,
      height >> 8,
      height & 255,
    ]);
  }

  @override
  void sendClipboard(String text) {
    if (_pasteboard) {
      if (!_local || _closed) throw const Problem('Take control first.');
      send(ApplePasteboard.publish(text));
      return;
    }
    if (text.length > 1024 * 1024 || text.runes.any((r) => r > 255)) {
      throw const Problem(
        'Classic VNC supports up to 1 MiB of Latin-1 text here.',
      );
    }
    final data = latin1.encode(text);
    final header = ByteData(8)
      ..setUint8(0, 6)
      ..setUint32(4, data.length);
    send([...header.buffer.asUint8List(), ...data]);
  }

  Future<void> _handshake(String? password) async {
    final user = vencryptUser;
    if (user != null) {
      if (password == null) throw const Problem('VeNCrypt needs credentials.');
      if (user.isEmpty) {
        send(vncResponse(password, await _read(16)));
      } else {
        final name = utf8.encode(user), secret = utf8.encode(password);
        final sizes = ByteData(8)
          ..setUint32(0, name.length)
          ..setUint32(4, secret.length);
        send([...sizes.buffer.asUint8List(), ...name, ...secret]);
      }
    } else {
      final banner = ascii.decode(await _read(12));
      _apple = password != null && banner == 'RFB 003.889\n';
      final version = switch (banner) {
        'RFB 003.008\n' => 8,
        'RFB 003.889\n' when password != null => 8,
        'RFB 003.007\n' when password != null => 7,
        'RFB 003.003\n' when password != null => 3,
        _ => throw const Problem(
          'Unsupported RFB version. Check the VNC server and port.',
        ),
      };
      send(ascii.encode('RFB 003.00$version\n'));
      // Only the authenticated Hermes WebSocket uses the None security type.
      final required = password == null ? 1 : 2;
      final types = version == 3
          ? [(await _data(4)).getUint32(0)]
          : await _read((await _read(1)).first);
      if (!types.contains(required)) {
        throw Problem(
          password == null ? 'Unsupported Hermes screen handshake.' : 'This server must offer VNC password authentication. Check its security settings.',
        );
      }
      if (version != 3) send([required]);
      if (password != null) send(vncResponse(password, await _read(16)));
    }
    if ((await _data(4)).getUint32(0) != 0) {
      throw Problem(
        password == null
            ? 'Screen access refused.'
            : 'VNC access refused. Check the device password.',
        401,
      );
    }
  }

  @override
  Future<void> run({String? password}) async {
    try {
      await _handshake(password);
      // Keep the existing shared RFB 3.8 session and input conventions.
      // Screen Sharing also supports its pasteboard on this transport.
      send([1]);
      final init = await _data(24);
      _resize(init.getUint16(0), init.getUint16(2));
      final name = await _read(init.getUint32(20));
      _pasteboard = _apple && ApplePasteboard.supported(name);
      if (_pasteboard) send(ApplePasteboard.viewerInfo());
      // Little endian RGBA, ZRLE, CopyRect, DesktopSize, raw fallback.
      _format(!phoneBroadcast && (meter?.reduced ?? false));
      localPointer(false);
      if (meter != null) await _pacer.wait(meter!.limit);
      _request(false);
      while (!_closed) {
        switch ((await _read(1))[0]) {
          case 0:
            final count = (await _data(3)).getUint16(1);
            var resized = false, dirty = false, requested = false;
            for (var i = 0; i < count; i++) {
              final rect = await _data(12);
              final x = rect.getUint16(0),
                  y = rect.getUint16(2),
                  w = rect.getUint16(4),
                  h = rect.getUint16(6);
              final encoding = rect.getInt32(8);
              if (encoding == -223) {
                _resize(w, h);
                resized = true;
                continue;
              }
              if (encoding == -239 || encoding == -314) {
                await _cursor(encoding, x, y, w, h);
                continue;
              }
              dirty = true;
              _bounds(x, y, w, h);
              if (!phoneBroadcast) mark(x, y, w, h);
              if (phoneBroadcast &&
                  (encoding != 7 ||
                      count != 1 ||
                      x != 0 ||
                      y != 0 ||
                      w != width ||
                      h != height)) {
                throw const FormatException('Expected a complete phone frame');
              }
              switch (encoding) {
                case 7 when phoneBroadcast:
                  if ((await _read(1)).first != 0x90) {
                    throw const FormatException('Expected JPEG');
                  }
                  final a = (await _read(1)).first;
                  int n = a & 127;
                  if (a >= 128) {
                    final b = (await _read(1)).first;
                    n |= (b & 127) << 7;
                    if (b >= 128) n |= (await _read(1)).first << 14;
                  }
                  // A phone sends a complete, host-paced JPEG. Overlap the
                  // next capture with this payload, with at most one ahead.
                  if (_visible && !_closed && meter?.limit == 60) {
                    _request(true);
                    requested = true;
                  }
                  jpeg = await _read(n);
                case 0:
                  final raw = await _data(w * h * (_small ? 2 : 4));
                  _raw(x, y, w, h, raw);
                case 1:
                  final source = await _data(4);
                  final sx = source.getUint16(0), sy = source.getUint16(2);
                  _bounds(sx, sy, w, h);
                  for (int i = 0; i < h; i++) {
                    final row = sy < y ? h - i - 1 : i;
                    final dest = (y + row) * width + x;
                    pixels.setRange(
                      dest,
                      dest + w,
                      pixels,
                      (sy + row) * width + sx,
                    );
                  }
                case 16:
                  _tiles(x, y, w, h, await _zrle(w, h));
                default:
                  throw const FormatException('Unknown RFB encoding');
              }
            }
            if (!resized && dirty) {
              meter?.frame();
              frame(Uint8List.view(pixels.buffer), width, height);
              if (!requested && !_closed && _visible && meter != null) {
                await _pacer.wait(meter!.limit);
              }
            }
            if (_closed) return;
            if (requested) continue;
            if (_visible || resized) {
              _request(!resized);
            } else {
              _deferred = !resized;
            }

          case 20 when _pasteboard:
            final header = await _data(3);
            final status = await _data(header.getUint16(1));
            if (status.lengthInBytes == 4 &&
                status.getUint16(0) == 1 &&
                status.getUint16(2) == 2) {
              if (_copy != null && !_passive) {
                _fetch();
              } else if (_local) {
                onClipboardChange?.call(null);
              }
            }
          case 31 when _pasteboard:
            await _readPasteboard();
          case 2:
            continue;
          case 3:
            final length = (await _data(7)).getInt32(3);
            final data = await _read(length.abs());
            if (length > 0 && length <= 1024 * 1024) {
              final copy = _copy;
              if (_local && copy != null && !copy.isCompleted) {
                copy.complete(latin1.decode(data));
              } else {
                final text = latin1.decode(data);
                if (onClipboard != null) {
                  onClipboard!(text);
                } else if (_local) {
                  onClipboardChange?.call(text);
                }
              }
            }
          default:
            throw const FormatException('Unknown RFB message');
        }
      }
    } finally {
      close();
      try {
        _decoder.close();
      } catch (_) {}
    }
  }

  // Raw RFB bytes already have the RGBA channel order we render. The
  // fourth byte is padding from the server, so always make it opaque.
  void _raw(int x, int y, int w, int h, ByteData raw) {
    final dest = pixels;
    final stride = width;
    if (_small) {
      var at = 0;
      for (int row = 0; row < h; row++) {
        final start = (y + row) * stride + x;
        for (int i = start; i < start + w; i++, at += 2) {
          dest[i] = rgb565(raw.getUint16(at, Endian.little));
        }
      }
      return;
    }
    final output = ByteData.view(dest.buffer);
    var at = 0;
    for (int row = 0; row < h; row++) {
      var i = ((y + row) * stride + x) * 4;
      final end = i + w * 4;
      const opaque = 0xff000000ff000000;
      for (; i + 32 <= end; i += 32, at += 32) {
        output.setUint64(
          i,
          raw.getUint64(at, Endian.little) | opaque,
          Endian.little,
        );
        output.setUint64(
          i + 8,
          raw.getUint64(at + 8, Endian.little) | opaque,
          Endian.little,
        );
        output.setUint64(
          i + 16,
          raw.getUint64(at + 16, Endian.little) | opaque,
          Endian.little,
        );
        output.setUint64(
          i + 24,
          raw.getUint64(at + 24, Endian.little) | opaque,
          Endian.little,
        );
      }
      for (; i + 8 <= end; i += 8, at += 8) {
        final pair = raw.getUint64(at, Endian.little);
        output.setUint64(i, pair | opaque, Endian.little);
      }
      if (i < end) {
        dest[i ~/ 4] = raw.getUint32(at, Endian.little) | 0xff000000;
        at += 4;
      }
    }
  }

  void _bounds(int x, int y, int w, int h) {
    if (x + w > width || y + h > height) {
      throw const FormatException('RFB bounds');
    }
  }

  Future<Uint8List> _zrle(int w, int h) async {
    final compressed = await _read((await _data(4)).getUint32(0));
    _inflated.limit = w * h * 5 + 1024;
    _decoder.add(compressed);
    return _inflated.bytes.takeBytes();
  }

  void _tiles(
    int left,
    int top,
    int w,
    int h,
    Uint8List bytes, {
    Uint32List? cursor,
  }) {
    final target = cursor ?? pixels;
    final stride = cursor == null ? width : w;
    var p = 0;
    int color() => cursor != null
        ? bytes[p++] |
              (bytes[p++] << 8) |
              (bytes[p++] << 16) |
              (bytes[p++] << 24)
        : _small
        ? rgb565(bytes[p++] | (bytes[p++] << 8))
        : 0xff000000 | bytes[p++] | (bytes[p++] << 8) | (bytes[p++] << 16);
    final palette = Uint32List(128);
    for (int y = top; y < top + h; y += 64) {
      final th = min(top + h - y, 64);
      for (int x = left; x < left + w; x += 64) {
        final tw = min(left + w - x, 64);
        final header = bytes[p++], size = header & 127;
        for (var i = 0; i < size; i++) {
          palette[i] = color();
        }
        if (header >= 128) {
          var j = 0;
          while (j < tw * th) {
            final index = size == 0 ? 0 : bytes[p++];
            if (size > 0 && (index & 127) >= size) {
              throw const FormatException('Palette index');
            }
            final value = size == 0 ? color() : palette[index & 127];
            int run = 1;
            if (size == 0 || index >= 128) {
              int b;
              do {
                b = bytes[p++];
                run += b;
              } while (b == 255);
            }
            if (j + run > tw * th) throw const FormatException('Tile overflow');
            while (run > 0) {
              final span = min(run, tw - j % tw),
                  start = (y + j ~/ tw) * stride + x + j % tw;
              target.fillRange(start, start + span, value);
              j += span;
              run -= span;
            }
          }
        } else {
          final bits = size <= 2
              ? 1
              : size <= 4
              ? 2
              : 4;
          for (int row = 0; row < th; row++) {
            final start = (y + row) * stride + x;
            if (size == 1) {
              target.fillRange(start, start + tw, palette[0]);
            } else if (size == 0) {
              for (int i = 0; i < tw; i++) {
                target[start + i] = color();
              }
            } else {
              for (int i = 0; i < tw; i++) {
                final bit = i * bits;
                final index =
                    (bytes[p + (bit >> 3)] >> (8 - bits - (bit & 7))) &
                    ((1 << bits) - 1);
                if (index >= size) throw const FormatException('Palette index');
                target[start + i] = palette[index];
              }
              p += (tw * bits + 7) ~/ 8;
            }
          }
        }
      }
    }
    if (p != bytes.length) throw const FormatException('Unexpected tile bytes');
  }

  static List<int> _key(int keysym, bool down) => [
    4,
    down ? 1 : 0,
    0,
    0,
    keysym >>> 24,
    (keysym >>> 16) & 255,
    (keysym >>> 8) & 255,
    keysym & 255,
  ];
  void _input(List<int> packet) {
    // Don't wait for paint, decode or the frame-rate limiter to send input.
    send(packet);
    final timing = meter;
    if (timing == null || _closed || !_visible) return;
    timing.input();
    _pacer.accelerate(timing.limit);
  }

  @override
  void key(int keysym, bool down) => _input(_key(keysym, down));

  // Keep the entire stroke in one WebSocket frame, including releases.
  @override
  void chord(int code, List<int> modifiers) => _input([
    for (final m in modifiers) ..._key(m, true),
    ..._key(code, true),
    ..._key(code, false),
    for (final m in modifiers.reversed) ..._key(m, false),
  ]);
  // Native input methods can commit a whole word in one edit. Keep every
  // press and release together and avoid a socket write per character.
  @override
  void typeKeys(Iterable<int> keys) {
    var packet = <int>[];
    for (final code in keys) {
      packet.addAll(_key(code, true));
      packet.addAll(_key(code, false));
      if (packet.length == 1024) {
        _input(packet);
        packet = <int>[];
      }
    }
    if (packet.isNotEmpty) _input(packet);
  }

  @override
  void pointer(int x, int y, int buttons) =>
      _input([5, buttons, x >> 8, x & 255, y >> 8, y & 255]);
}

class _Inflated implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);
  int limit = 0;
  @override
  void add(List<int> data) {
    if (bytes.length + data.length > limit) {
      throw const FormatException('Oversized tile stream');
    }
    bytes.add(data);
  }

  @override
  void close() {}
}
