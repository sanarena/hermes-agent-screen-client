import 'package:flutter/material.dart';

// Shared by the library, native viewer windows and their overlays.
const bg = Color(0xff0c0d13),
    panel = Color(0xff191b25),
    raised = Color(0xff21232f),
    line = Color(0xff323441),
    muted = Color(0xffa6a9bc),
    ink = Color(0xfff6f6fd),
    iris = Color(0xffb7acff),
    mint = Color(0xff61e7bb),
    sky = Color(0xff83c7ff),
    amber = Color(0xffffc780);
const caption = TextStyle(color: muted, fontSize: 13, height: 1.36);
const heading = TextStyle(
  fontSize: 18,
  fontWeight: FontWeight.w600,
  letterSpacing: -.45,
);

RoundedRectangleBorder outline(double radius, [Color color = line]) =>
    RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(radius),
      side: BorderSide(color: color),
    );

final screensTheme = _screensTheme();

ThemeData _screensTheme() {
  const scheme = ColorScheme.dark(
    primary: iris,
    onPrimary: Color(0xff191239),
    primaryContainer: Color(0xff393257),
    onPrimaryContainer: ink,
    secondary: mint,
    onSecondary: bg,
    secondaryContainer: Color(0xff1a453c),
    onSecondaryContainer: ink,
    tertiary: sky,
    surface: panel,
    surfaceContainerLowest: bg,
    surfaceContainerLow: panel,
    surfaceContainer: raised,
    surfaceContainerHigh: Color(0xff282a38),
    surfaceContainerHighest: line,
    onSurface: ink,
    onSurfaceVariant: muted,
    outline: Color(0xff55576a),
    outlineVariant: line,
    surfaceTint: Colors.transparent,
    error: Color(0xffff959f),
  );
  OutlineInputBorder input(Color c, [double w = 1]) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(14),
    borderSide: BorderSide(color: c, width: w),
  );
  final type = ThemeData(colorScheme: scheme).textTheme;
  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: bg,
    dividerColor: line,
    dividerTheme: const DividerThemeData(color: line, thickness: 1),
    hoverColor: iris.withValues(alpha: .07),
    focusColor: iris.withValues(alpha: .14),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 450),
      decoration: BoxDecoration(
        color: ink,
        borderRadius: BorderRadius.circular(9),
      ),
      textStyle: type.labelLarge!.copyWith(
        color: bg,
        fontWeight: FontWeight.w500,
        fontSize: 13,
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: panel,
      shape: outline(24),
      elevation: 18,
      shadowColor: Colors.black54,
      barrierColor: const Color(0xad05050c),
      titleTextStyle: type.titleLarge!.copyWith(
        color: ink,
        fontSize: 22,
        fontWeight: FontWeight.w600,
        letterSpacing: -.6,
      ),
      contentTextStyle: type.bodyMedium!.copyWith(
        color: const Color(0xffc7c9d7),
        fontSize: 14,
        height: 1.44,
      ),
      actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: panel,
      modalBarrierColor: Color(0xad05050c),
      dragHandleColor: Color(0xff56586b),
      dragHandleSize: Size(38, 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: raised,
      shape: outline(16, const Color(0xff404251)),
      elevation: 10,
      labelTextStyle: WidgetStatePropertyAll(
        type.labelLarge!.copyWith(
          color: ink,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: raised,
      contentTextStyle: type.bodyMedium!.copyWith(color: ink, fontSize: 14),
      actionTextColor: iris,
      shape: outline(14),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xff11121a),
      border: input(line),
      enabledBorder: input(const Color(0xff393b4a)),
      focusedBorder: input(iris, 1.6),
      errorBorder: input(scheme.error),
      labelStyle: const TextStyle(fontSize: 15, color: muted),
      floatingLabelStyle: const TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w500,
      ),
      hintStyle: const TextStyle(color: Color(0xff9498ad), fontSize: 14),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    ),
    iconTheme: const IconThemeData(color: Color(0xffd0d2df)),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
        textStyle: type.labelLarge!.copyWith(
          fontWeight: FontWeight.w600,
          fontSize: 14,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 19, vertical: 15),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: ink,
        side: const BorderSide(color: Color(0xff444657)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
  );
}

/// A single, static wash of light behind the navigation.
const libraryLight = BoxDecoration(
  gradient: RadialGradient(
    center: Alignment(-.7, -1.13),
    radius: 1.35,
    colors: [Color(0xff221f3a), Color(0xff13141f), bg],
    stops: [0, .54, 1],
  ),
);

class DialogHeading extends StatelessWidget {
  const DialogHeading(this.icon, this.title, {this.tint = iris, super.key});
  final IconData icon;
  final String title;
  final Color tint;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      IconWell(icon, color: tint, size: 38),
      const SizedBox(width: 12),
      Expanded(child: Text(title)),
    ],
  );
}

class IconWell extends StatelessWidget {
  const IconWell(this.icon, {this.color = iris, this.size = 44, super.key});
  final Color color;
  final IconData icon;
  final double size;
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(size * .31),
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [color.withValues(alpha: .21), color.withValues(alpha: .075)],
      ),
      border: Border.all(color: color.withValues(alpha: .18)),
    ),
    child: Icon(icon, color: color, size: size * .54),
  );
}

/// Two linked displays form the app mark at any scale.
class ScreenMark extends CustomPainter {
  const ScreenMark();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 44, size.height / 44);
    const rect = Rect.fromLTWH(0, 0, 44, 44);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(14)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xffc5bfff), Color(0xff8a78ff), Color(0xff5341cb)],
        ).createShader(rect),
    );
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..color = ink
      ..strokeCap = StrokeCap.round;
    canvas.drawPath(
      Path()
        ..moveTo(12, 26)
        ..lineTo(11, 26)
        ..quadraticBezierTo(8, 26, 8, 23)
        ..lineTo(8, 14)
        ..quadraticBezierTo(8, 11, 11, 11)
        ..lineTo(25, 11)
        ..quadraticBezierTo(28, 11, 28, 14),
      stroke,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(15, 18, 21, 15),
        const Radius.circular(3.5),
      ),
      stroke,
    );
    canvas.drawCircle(const Offset(30.5, 27.7), 1.8, Paint()..color = ink);
  }

  @override
  bool shouldRepaint(ScreenMark oldDelegate) => false;
}
