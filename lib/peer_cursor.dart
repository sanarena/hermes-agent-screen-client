import 'dart:typed_data';

import 'rfb.dart';

// HSC, version, width, height, hotX, hotY, then premultiplied RGBA.
// Bound each message below 64 KiB, including for large custom pointers.
CursorShape? peerCursor(Uint8List bytes) {
  if (bytes.length < 8 ||
      bytes[0] != 72 ||
      bytes[1] != 83 ||
      bytes[2] != 67 ||
      bytes[3] != 1) {
    return null;
  }
  final w = bytes[4], h = bytes[5], x = bytes[6], y = bytes[7];
  if (w > 96 || h > 96 || x >= w || y >= h || bytes.length != 8 + w * h * 4) {
    return null;
  }
  return CursorShape(w, h, x, y, Uint8List.sublistView(bytes, 8));
}
