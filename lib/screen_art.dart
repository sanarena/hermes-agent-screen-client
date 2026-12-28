import 'package:flutter/material.dart';

import 'design.dart';

/// Vector wallpaper for the welcome artwork and screens without a snapshot.
/// The paths are static. A real preview replaces the entire painting.
class ScreenArt extends CustomPainter {
  const ScreenArt.welcome() : seed = null;
  const ScreenArt.placeholder(String this.seed);
  final String? seed;

  static const palettes = [
    [
      Color(0xff100c31),
      Color(0xff5033c7),
      Color(0xffae85ff),
      Color(0xffffc6ee),
    ],
    [
      Color(0xff061638),
      Color(0xff1846bb),
      Color(0xff34c3ed),
      Color(0xffa4ffe9),
    ],
    [
      Color(0xff280f32),
      Color(0xff903178),
      Color(0xffff796f),
      Color(0xffffc680),
    ],
    [
      Color(0xff0a2131),
      Color(0xff06637b),
      Color(0xff30d2bf),
      Color(0xffbbffc9),
    ],
  ];

  void wallpaper(Canvas canvas, Rect box, int index) {
    final colors = palettes[index];
    canvas.save();
    canvas.translate(box.left, box.top);
    canvas.scale(box.width / 320, box.height / 180);
    const area = Rect.fromLTWH(0, 0, 320, 180);
    canvas.clipRect(area);
    canvas.drawRect(
      area,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(.35, -1.2),
          radius: 1.55,
          colors: [colors[3], colors[2], colors[1], colors[0]],
          stops: const [0, .28, .59, 1],
        ).createShader(area),
    );
    void fold(Path path, Alignment begin, Alignment end, List<Color> ramp) {
      canvas.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: begin,
            end: end,
            colors: ramp,
          ).createShader(area),
      );
    }

    fold(
      Path()
        ..moveTo(-5, 5)
        ..cubicTo(105, 6, 50, 154, 215, 95)
        ..lineTo(304, 194)
        ..lineTo(-5, 194)
        ..close(),
      Alignment.topLeft,
      Alignment.bottomCenter,
      [colors[2], colors[1], colors[0]],
    );
    fold(
      Path()
        ..moveTo(-5, 158)
        ..cubicTo(160, 168, 113, -32, 335, -12)
        ..lineTo(335, 190)
        ..lineTo(-5, 190)
        ..close(),
      const Alignment(-.7, -.5),
      const Alignment(.1, .52),
      [colors[3], colors[2], colors[1], colors[0]],
    );
    fold(
      Path()
        ..moveTo(48, 192)
        ..cubicTo(222, 157, 179, 1, 326, 18)
        ..lineTo(330, 195)
        ..close(),
      const Alignment(0, -.8),
      const Alignment(.76, .52),
      [colors[3], colors[2], colors[1], colors[0]],
    );
    fold(
      Path()
        ..moveTo(105, 194)
        ..cubicTo(228, 135, 301, 126, 336, 50)
        ..lineTo(336, 195)
        ..close(),
      Alignment.centerRight,
      Alignment.bottomRight,
      [colors[3], colors[2], colors[1]],
    );
    canvas.restore();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final box = Offset.zero & size;
    if (seed != null) {
      wallpaper(
        canvas,
        box,
        seed!.codeUnits.fold<int>(0, (n, b) => n + b) % palettes.length,
      );
      canvas.drawRect(box, Paint()..color = const Color(0x94080b17));
      return;
    }
    canvas.save();
    canvas.scale(size.width / 440, size.height / 248);
    void frame(Rect rect, double radius, Paint paint) => canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      paint,
    );
    for (final i in [0, 1, 2]) {
      canvas.drawOval(
        Rect.fromCenter(
          center: const Offset(226, 127),
          width: 362 + i * 40,
          height: 141 + i * 34,
        ),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = iris.withValues(alpha: .21 - i * .054),
      );
    }
    for (final offset in const [
      Offset(43, 127),
      Offset(341, 41),
      Offset(392, 184),
    ]) {
      canvas.drawCircle(
        offset,
        5,
        Paint()..color = iris.withValues(alpha: .19),
      );
      canvas.drawCircle(offset, 2.4, Paint()..color = iris);
    }
    void device(Rect shell, double r, int index) {
      canvas.drawShadow(
        Path()..addRRect(RRect.fromRectAndRadius(shell, Radius.circular(r))),
        Colors.black87,
        12,
        false,
      );
      frame(
        shell,
        r,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xfff0eaff),
              Color(0xff615b8b),
              Color(0xff28253d),
              Color(0xffbebdde),
            ],
          ).createShader(shell),
      );
      frame(
        shell.deflate(1.6),
        r - 1,
        Paint()..color = const Color(0xff0a0a16),
      );
      final screen = shell.deflate(6);
      canvas.save();
      canvas.clipRRect(RRect.fromRectAndRadius(screen, Radius.circular(r - 5)));
      wallpaper(canvas, screen, index);
      canvas.restore();
    }

    canvas.save();
    canvas.translate(75, 54);
    canvas.rotate(-.083);
    device(const Rect.fromLTWH(0, 0, 254, 157), 16, 0);
    frame(
      const Rect.fromLTWH(-14, 155, 282, 7),
      3,
      Paint()
        ..shader = const LinearGradient(
          colors: [
            Color(0xff76769a),
            Color(0xffe1e2ff),
            Color(0xff8786ac),
            Color(0xffc2bfec),
          ],
        ).createShader(const Rect.fromLTWH(-14, 155, 282, 7)),
    );
    frame(
      const Rect.fromLTWH(103, 155, 48, 3),
      1.5,
      Paint()..color = const Color(0xff4a4967),
    );
    canvas.restore();
    canvas.save();
    canvas.translate(282, 81);
    canvas.rotate(.104);
    device(const Rect.fromLTWH(0, 0, 80, 150), 18, 1);
    frame(const Rect.fromLTWH(28, 9, 24, 6), 4, Paint()..color = bg);
    frame(const Rect.fromLTWH(26, 138, 28, 2), 1, Paint()..color = ink);
    canvas.restore();
    canvas.save();
    canvas.translate(195, 94);
    canvas.rotate(-.17);
    final cursor = Path()
      ..moveTo(0, 0)
      ..lineTo(12, 48)
      ..lineTo(21, 32)
      ..lineTo(36, 47)
      ..lineTo(45, 38)
      ..lineTo(29, 23)
      ..lineTo(47, 15)
      ..close();
    canvas.drawShadow(cursor, Colors.black, 6, false);
    canvas.drawPath(
      cursor,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..strokeJoin = StrokeJoin.round
        ..color = const Color(0xff191333),
    );
    canvas.drawPath(cursor, Paint()..color = ink);
    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(ScreenArt oldDelegate) => seed != oldDelegate.seed;
}
