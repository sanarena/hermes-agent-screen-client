import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'hermes.dart';

/// Apple Screen Sharing's pasteboard messages on an authenticated RFB stream.
/// All counts and lengths are big-endian. Each transfer has its own zlib stream.
class ApplePasteboard {
  static const maxArchive = 16 * 1024 * 1024;
  static const maxText = 1024 * 1024;
  static const _text = 'public.utf8-plain-text';

  static bool supported(Uint8List name) {
    // A Mac advertising 003.889 normally sends just its name on the
    // standard 3.8 transport. Respect explicit limits if an extended
    // ServerInit with a command bitmap is present.
    if (name.length < 22 || name[0] != 0 || name[1] != 0) return true;
    if (name[5] & 0x10 == 0 || name[5] & 1 != 0) return false;
    bool has(int op) => name[6 + (op >> 3)] & (128 >> (op & 7)) != 0;
    return [10, 11, 21, 31, 33].every(has);
  }

  static Uint8List viewerInfo() {
    // Generic viewer. Only advertise messages the reader actually consumes.
    final v = ByteData(66)
      ..setUint8(0, 0x21)
      ..setUint16(2, 62)
      ..setUint16(4, 1)
      ..setUint32(6, 2)
      ..setUint32(10, 1)
      ..setUint32(14, 9)
      ..setUint32(18, 1)
      ..setUint32(22, 26)
      ..setUint8(34, 0xb0) // framebuffer, bell, cut text
      ..setUint8(36, 0x08) // MiscStatus
      ..setUint8(37, 0x01); // pasteboard
    return v.buffer.asUint8List();
  }

  static List<int> monitor(bool enabled) => [
    if (enabled) ...[10, 0, 0, 1],
    21,
    0,
    0,
    enabled ? 1 : 2,
    0,
    0,
    0,
    0,
    if (!enabled) ...[10, 0, 0, 0],
  ];

  static Uint8List fetch(int id) =>
      (ByteData(8)
            ..setUint8(0, 11)
            ..setUint32(4, id))
          .buffer
          .asUint8List();

  static Uint8List publish(String text) {
    if (text.length > maxText) throw const Problem('Copy up to 1 MiB of text.');
    final value = utf8.encode(text);
    if (value.length > maxText) {
      throw const Problem('Copy up to 1 MiB of text.');
    }
    final name = ascii.encode(_text);
    final raw = Uint8List(20 + name.length + value.length);
    ByteData.sublistView(raw)
      ..setUint32(0, 1)
      ..setUint32(4, name.length)
      // No reserved flags or metadata tags.
      ..setUint32(16 + name.length, value.length);
    raw.setAll(8, name);
    raw.setAll(20 + name.length, value);
    final packed = _filter(RawZLibFilter.deflateFilter(), raw, maxArchive);
    final packet = Uint8List(16 + packed.length);
    ByteData.sublistView(packet)
      ..setUint8(0, 31)
      ..setUint32(8, raw.length)
      ..setUint32(12, packed.length);
    packet.setAll(16, packed);
    return packet;
  }

  // Apple uses Z_SYNC_FLUSH instead of a final zlib trailer. Check the
  // negotiated bound before retaining each chunk, including for corrupt data.
  static Uint8List _filter(RawZLibFilter filter, Uint8List data, int limit) {
    filter.process(data, 0, data.length);
    final bytes = BytesBuilder(copy: false);
    while (true) {
      final part = filter.processed();
      if (part == null) return bytes.takeBytes();
      if (bytes.length + part.length > limit) {
        throw const FormatException('Invalid pasteboard size');
      }
      bytes.add(part);
    }
  }

  static String? read(Uint8List packed, int size) {
    if (size > maxArchive || packed.length > maxArchive) {
      throw const Problem('The Mac clipboard is too large. Copy plain text.');
    }
    if (packed.isEmpty && size == 0) return null;
    final bytes = _filter(RawZLibFilter.inflateFilter(), packed, size);
    if (bytes.length != size) throw const FormatException('Short pasteboard');
    final fields = ByteData.sublistView(bytes);
    int offset = 0;
    int count() {
      if (offset + 4 > size) throw const FormatException('Short field');
      offset += 4;
      return fields.getUint32(offset - 4);
    }

    Uint8List field() {
      final length = count();
      if (length > size - offset) throw const FormatException('Short data');
      offset += length;
      return Uint8List.sublistView(bytes, offset - length, offset);
    }

    // A copy may contain multiple items with HTML, images and text flavors.
    int budget = 65536;
    while (offset < size) {
      if (--budget < 0) throw const FormatException('Too many items');
      final formats = count();
      for (int i = 0; i < formats; i++) {
        if (--budget < 0) throw const FormatException('Too many formats');
        final name = field();
        count();
        final tags = count();
        if ((budget -= tags) < 0) throw const FormatException('Too many tags');
        for (int j = 0; j < tags; j++) {
          field();
          field();
        }
        final data = field();
        if (name.length == _text.length &&
            latin1.decode(name) == _text &&
            data.isNotEmpty) {
          if (data.length > maxText) {
            throw const Problem('Copy up to 1 MiB of text.');
          }
          return utf8.decode(data);
        }
      }
    }
    return null;
  }
}
