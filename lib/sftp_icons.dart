import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

enum FileKind {
  folder('Folder', Icons.folder_rounded, Color(0xff56b6ff)),
  image('Image', Icons.landscape_rounded, Color(0xff23a47c)),
  audio('Audio', Icons.music_note_rounded, Color(0xffe05588)),
  video('Video', Icons.play_arrow_rounded, Color(0xff9063dc)),
  pdf('PDF', Icons.picture_as_pdf_rounded, Color(0xffe65754)),
  archive('Archive', Icons.inventory_2_rounded, Color(0xffb78050)),
  code('Source code', Icons.code_rounded, Color(0xff5366ce)),
  sheet('Spreadsheet', Icons.grid_on_rounded, Color(0xff24985d)),
  slides('Presentation', Icons.slideshow_rounded, Color(0xffe5803a)),
  document('Document', Icons.subject_rounded, Color(0xff4386dd)),
  text('Text', Icons.notes_rounded, Color(0xff677c98)),
  link('Link', Icons.link, Color(0xff74768b)),
  file('File', Icons.insert_drive_file_outlined, Color(0xff8993a6));

  const FileKind(this.label, this.icon, this.color);
  final String label;
  final IconData icon;
  final Color color;
  static FileKind of(SftpName item) {
    if (item.attr.isDirectory) return folder;
    if (item.attr.isSymbolicLink) return link;
    final dot = item.filename.lastIndexOf('.');
    if (dot < 1) return file;
    return switch (item.filename.substring(dot + 1).toLowerCase()) {
      'png' ||
      'jpg' ||
      'jpeg' ||
      'webp' ||
      'gif' ||
      'svg' ||
      'avif' ||
      'heic' ||
      'tif' ||
      'bmp' => image,
      'mp3' || 'm4a' || 'wav' || 'ogg' || 'flac' || 'aac' => audio,
      'mp4' || 'mov' || 'avi' || 'webm' || 'mkv' || 'm4v' => video,
      'pdf' => pdf,
      'tar' ||
      'zip' ||
      'gz' ||
      'rar' ||
      '7z' ||
      'tgz' ||
      'xz' ||
      'bz2' ||
      'zst' => archive,
      'js' ||
      'ts' ||
      'tsx' ||
      'jsx' ||
      'py' ||
      'html' ||
      'css' ||
      'sh' ||
      'rs' ||
      'swift' ||
      'go' ||
      'cpp' ||
      'c' ||
      'h' ||
      'java' ||
      'json' ||
      'yaml' ||
      'yml' ||
      'php' ||
      'rb' ||
      'xml' ||
      'dart' ||
      'sql' => code,
      'xls' || 'xlsx' || 'csv' || 'numbers' || 'ods' => sheet,
      'key' || 'ppt' || 'pptx' => slides,
      'doc' || 'docx' || 'rtf' || 'odt' || 'pages' => document,
      'md' || 'txt' || 'log' || 'ini' || 'conf' || 'toml' => text,
      _ => file,
    };
  }
}

// Draw at the current pixel density. No file contents or thumbnails are fetched.
class FileGlyph extends StatelessWidget {
  final FileKind kind;
  final double size;
  const FileGlyph(this.kind, this.size, {super.key});

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: CustomPaint(
      painter: _Paper(kind == FileKind.folder),
      child: kind == FileKind.folder
          ? null
          : Center(
              child: Padding(
                padding: EdgeInsets.only(top: size * .14),
                child: Icon(kind.icon, size: size * .53, color: kind.color),
              ),
            ),
    ),
  );
}

class _Paper extends CustomPainter {
  const _Paper(this.folder);
  final bool folder;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 64);
    final paint = Paint();
    if (folder) {
      final back = Path()
        ..moveTo(2, 19)
        ..quadraticBezierTo(2, 10, 10, 10)
        ..lineTo(23, 10)
        ..cubicTo(27, 10, 29, 16, 34, 16)
        ..lineTo(55, 16)
        ..quadraticBezierTo(62, 16, 62, 23)
        ..lineTo(62, 47)
        ..lineTo(2, 47)
        ..close();
      canvas.drawPath(back, paint..color = const Color(0xff248be2));
      canvas.drawRRect(
        RRect.fromLTRBR(5, 20, 59, 39, const Radius.circular(3)),
        paint..color = const Color(0xffc7ebff),
      );
      final front = RRect.fromLTRBR(2, 23, 62, 55, const Radius.circular(6));
      canvas.drawRRect(
        front,
        paint
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xff85daff), Color(0xff37a3f6)],
          ).createShader(front.outerRect),
      );
      canvas.drawRRect(
        front,
        paint
          ..shader = null
          ..style = PaintingStyle.stroke
          ..strokeWidth = .9
          ..color = const Color(0x608de4ff),
      );
    } else {
      final page = Path()
        ..moveTo(10, 9)
        ..quadraticBezierTo(10, 3, 16, 3)
        ..lineTo(38, 3)
        ..lineTo(54, 19)
        ..lineTo(54, 55)
        ..quadraticBezierTo(54, 61, 48, 61)
        ..lineTo(16, 61)
        ..quadraticBezierTo(10, 61, 10, 55)
        ..close();
      canvas.drawPath(
        page,
        paint
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.white, Color(0xffdce5f2)],
          ).createShader(page.getBounds()),
      );
      canvas.drawPath(
        Path()
          ..moveTo(38, 3)
          ..lineTo(38, 14)
          ..quadraticBezierTo(38, 19, 43, 19)
          ..lineTo(54, 19)
          ..close(),
        paint
          ..shader = null
          ..color = const Color(0xffb6c4d6),
      );
    }
  }

  @override
  bool shouldRepaint(_Paper oldDelegate) => oldDelegate.folder != folder;
}
