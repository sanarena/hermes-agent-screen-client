import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'rfb.dart';

// Keep a base texture and replace only changed tiles on small updates.
// Large updates go through the full-frame fast path.
class DesktopFrame {
  final ui.Image base;
  final Map<int, ui.Image> overlay;
  final DesktopStream owner;
  DesktopFrame(this.owner, this.base, this.overlay);
  bool _painted = false;
  void recordPaint() {
    // Camera moves and redraws of the same texture are not new frames.
    if (_painted) return;
    _painted = true;
    owner.meter?.painted();
  }

  int get width => base.width;
  int get height => base.height;
  void dispose() {
    base.dispose();
    for (final img in overlay.values) {
      img.dispose();
    }
  }

  static Future<ui.Image> decode(Uint8List bytes, int w, int h) {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      bytes,
      w,
      h,
      ui.PixelFormat.rgba8888,
      done.complete,
    );
    return done.future;
  }

  static Future<DesktopFrame> next(
    DesktopStream stream,
    DesktopFrame? previous,
  ) async {
    final w = stream.width, h = stream.height;
    final dirty = stream.changed.toList();
    stream.changed.clear();
    final jpeg = stream.jpeg;
    if (jpeg != null) {
      final buffer = await ui.ImmutableBuffer.fromUint8List(jpeg);
      try {
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        try {
          if (descriptor.width != w || descriptor.height != h) {
            throw const FormatException('Unexpected JPEG size');
          }
          final codec = await descriptor.instantiateCodec();
          try {
            return DesktopFrame(stream, (await codec.getNextFrame()).image, {});
          } finally {
            codec.dispose();
          }
        } finally {
          descriptor.dispose();
        }
      } finally {
        buffer.dispose();
      }
    }
    const t = DesktopStream.tile;
    // Sparse changes can eventually touch every tile. Rebase before the
    // overlays grow into another full texture and hundreds of draw calls.
    final overlayLimit = math.min(32, math.max(6, w * h ~/ (t * t * 3)));
    bool needsRebase(DesktopFrame previous) {
      final current = previous.overlay;
      if (current.length + dirty.length <= overlayLimit) return false;
      final added = dirty.where((id) => !current.containsKey(id)).length;
      return current.length + added > overlayLimit;
    }

    if (previous == null ||
        previous.owner != stream ||
        previous.width != w ||
        previous.height != h ||
        dirty.isEmpty ||
        dirty.length > 6 ||
        needsRebase(previous) ||
        dirty.length * t * t * 2 >= w * h) {
      return DesktopFrame(
        stream,
        await decode(Uint8List.view(stream.pixels.buffer), w, h),
        {},
      );
    }
    final updates = <int, Future<ui.Image>>{};
    for (final id in dirty) {
      final x = id % DesktopStream.columns * t,
          y = id ~/ DesktopStream.columns * t;
      final tw = math.min(w - x, t), th = math.min(h - y, t);
      final patch = Uint32List(tw * th);
      for (int row = 0; row < th; row++) {
        patch.setRange(
          row * tw,
          (row + 1) * tw,
          stream.pixels,
          (y + row) * w + x,
        );
      }
      updates[id] = decode(Uint8List.view(patch.buffer), tw, th);
    }
    final copy = DesktopFrame(stream, previous.base.clone(), {
      for (final entry in previous.overlay.entries)
        if (!updates.containsKey(entry.key)) entry.key: entry.value.clone(),
    });
    for (final entry in updates.entries) {
      copy.overlay[entry.key] = await entry.value;
    }
    return copy;
  }

  void paint(ui.Canvas canvas, ui.Rect dest, ui.Paint paint) {
    canvas.save();
    canvas.translate(dest.left, dest.top);
    canvas.scale(dest.width / width, dest.height / height);
    canvas.drawImage(base, ui.Offset.zero, paint);
    for (final item in overlay.entries) {
      final x = item.key % DesktopStream.columns * DesktopStream.tile,
          y = item.key ~/ DesktopStream.columns * DesktopStream.tile;
      canvas.drawImage(
        item.value,
        ui.Offset(x.toDouble(), y.toDouble()),
        paint,
      );
    }
    canvas.restore();
  }
}
