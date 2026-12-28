import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'frame.dart';
import 'rfb.dart';
import 'trackpad.dart';

/// Only changes shape on a new RFB cursor rectangle. Normal pointer motion
/// stays local, with no widget rebuilds or desktop texture uploads.
class RemoteCursorLayer extends StatelessWidget {
  final ValueListenable<CursorShape?> cursor;
  final Trackpad pad;
  final bool native;
  const RemoteCursorLayer({
    super.key,
    required this.cursor,
    required this.pad,
    required this.native,
  });

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<CursorShape?>(
    valueListenable: cursor,
    builder: (_, shape, _) {
      if (native && pad.zoom == 1) {
        // Leave the toolbar and any letterbox margins to Flutter.
        if (shape == null) return const SizedBox.shrink();
        return Stack(
          children: [
            Positioned.fromRect(
              rect: pad.destination,
              child: MouseRegion(cursor: _MacCursor(shape)),
            ),
          ],
        );
      }
      return IgnorePointer(
        child: RepaintBoundary(child: _PaintedCursor(pad, shape)),
      );
    },
  );
}

class _MacCursor extends MouseCursor {
  final CursorShape shape;
  const _MacCursor(this.shape);
  @override
  String get debugDescription => 'Remote cursor';
  @override
  MouseCursorSession createSession(int device) =>
      _MacCursorSession(this, device);
  @override
  bool operator ==(Object other) =>
      other is _MacCursor && identical(shape, other.shape);
  @override
  int get hashCode => identityHashCode(shape);
}

class _MacCursorSession extends MouseCursorSession {
  _MacCursorSession(_MacCursor super.cursor, super.device);
  @override
  Future<void> activate() async {
    final s = (cursor as _MacCursor).shape;
    await const MethodChannel('dev.hermesscreens/keys')
        .invokeMethod<void>('cursorShape', {
          'width': s.width,
          'height': s.height,
          'x': s.hotX,
          'y': s.hotY,
          'rgba': s.rgba,
        });
  }

  @override
  void dispose() {} // The next region activates its own cursor.
}

class _PaintedCursor extends StatefulWidget {
  final Trackpad pad;
  final CursorShape? shape;
  const _PaintedCursor(this.pad, this.shape);
  @override
  State<_PaintedCursor> createState() => _PaintedCursorState();
}

class _PaintedCursorState extends State<_PaintedCursor> {
  CursorShape? current;
  ui.Image? bitmap;
  bool decoding = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void didUpdateWidget(_PaintedCursor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.shape != oldWidget.shape) load();
  }

  // Keep the previous cursor until its replacement is decoded. Animated
  // cursors can supersede an in-flight decode, so only commit the latest.
  Future<void> load() async {
    final next = widget.shape;
    if (next == null || next.hidden) {
      bitmap?.dispose();
      bitmap = null;
      current = next;
      return;
    }
    if (decoding || next == current) return;
    decoding = true;
    final image = await DesktopFrame.decode(next.rgba, next.width, next.height);
    decoding = false;
    if (!mounted || next != widget.shape) {
      image.dispose();
      if (mounted) load();
      return;
    }
    setState(() {
      bitmap?.dispose();
      bitmap = image;
      current = next;
    });
  }

  @override
  void dispose() {
    bitmap?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: CursorPainter(widget.pad, current, bitmap),
    size: Size.infinite,
  );
}

class CursorPainter extends CustomPainter {
  final Trackpad pad;
  final CursorShape? shape;
  final ui.Image? bitmap;
  CursorPainter(this.pad, this.shape, this.bitmap) : super(repaint: pad);
  static final _paint = Paint()..filterQuality = FilterQuality.low;
  static final _arrow = Path()
    ..moveTo(0, 0)
    ..lineTo(0, 21)
    ..lineTo(5.2, 16.3)
    ..lineTo(9.4, 25)
    ..lineTo(14, 22.9)
    ..lineTo(9.8, 14.4)
    ..lineTo(17, 14.4)
    ..close();
  static final _outline = Paint()
    ..color = Colors.black
    ..strokeWidth = 3
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round;
  static final _fill = Paint()..color = Colors.white;
  @override
  void paint(Canvas canvas, Size size) {
    if ((!pad.showPointer && pad.zoom == 1) || shape?.hidden == true) return;
    final pos = pad.local;
    final sizeFactor = pad.cursorScale;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final sprite = bitmap;
    if (sprite != null && shape != null) {
      // Apply the native size limit before zoom, including for large custom
      // pointers. The tip and bitmap must always use the same multiplier.
      final scale =
          sizeFactor *
          math.min(1.0, 128 / math.max(sprite.width, sprite.height));
      final origin = pos - Offset(shape!.hotX * scale, shape!.hotY * scale);
      canvas.drawImageRect(
        sprite,
        Rect.fromLTWH(0, 0, sprite.width.toDouble(), sprite.height.toDouble()),
        origin & Size(sprite.width * scale, sprite.height * scale),
        _paint,
      );
    } else {
      canvas.translate(pos.dx, pos.dy);
      canvas.scale(
        pos.dx > size.width - 20 * sizeFactor ? -sizeFactor : sizeFactor,
        pos.dy > size.height - 28 * sizeFactor ? -sizeFactor : sizeFactor,
      );
      canvas.drawPath(_arrow, _outline);
      canvas.drawPath(
        _arrow,
        _fill
          ..color = pad.buttons == 0 ? Colors.white : const Color(0xff70ead1),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(CursorPainter old) =>
      shape != old.shape || pad != old.pad || bitmap != old.bitmap;
}

/// The host cursor is part of the WebRTC video. Give touch users a local,
/// frame-synchronous target during gestures without drawing another arrow.
class TouchTargetPainter extends CustomPainter {
  TouchTargetPainter(this.pad) : super(repaint: pad);
  final Trackpad pad;
  static final _edge = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3
    ..color = Colors.black54;
  static final _ring = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.5
    ..color = const Color(0xff70ead1);

  @override
  void paint(Canvas canvas, Size size) {
    if (!pad.touching || pad.screen.isEmpty) return;
    final radius = (pad.buttons != 0 ? 6.0 : 9.0) * math.sqrt(pad.zoom);
    canvas.drawCircle(pad.local, radius, _edge);
    canvas.drawCircle(pad.local, radius, _ring);
  }

  @override
  bool shouldRepaint(TouchTargetPainter old) => pad != old.pad;
}
