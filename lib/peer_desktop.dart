import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';

import 'hermes.dart';
import 'transfers.dart' show fileBridge;

const hostPlatform = MethodChannel('dev.hermesscreens/host');
bool get pcDesktop => Platform.isWindows || Platform.isLinux;

Future<List<String>?> choosePeerFiles({bool one = false}) async {
  if (!pcDesktop) return fileBridge.invokeListMethod<String>('pickFiles');
  final selector = FileSelectorPlatform.instance;
  if (one) {
    final file = await selector.openFile(confirmButtonText: 'Send to viewer');
    return file == null ? null : [file.path];
  }
  return (await selector.openFiles(confirmButtonText: 'Send'))
      .map((f) => f.path)
      .toList();
}

Future<String?> peerDestination() => pcDesktop
    ? FileSelectorPlatform.instance.getDirectoryPathWithOptions(
        const FileDialogOptions(confirmButtonText: 'Receive here'),
      )
    : fileBridge.invokeMethod<String>('destination');

Future<Uint8List?> readDesktopImage() =>
    hostPlatform.invokeMethod<Uint8List>('readPng');

Future<void> writeDesktopImage(
  Uint8List bytes, {
  bool Function()? allowed,
}) async {
  if (bytes.length > maxMedia) {
    throw const Problem('Clipboard image too large.');
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      if (descriptor.width * descriptor.height > 24000000) {
        throw const Problem('Clipboard image too large.');
      }
      final codec = await descriptor.instantiateCodec();
      try {
        final frame = await codec.getNextFrame();
        try {
          final png = await frame.image.toByteData(
            format: ui.ImageByteFormat.png,
          );
          if (png == null || png.lengthInBytes > maxMedia) {
            throw const Problem('Clipboard image too large.');
          }
          if (allowed?.call() == false) return;
          await hostPlatform.invokeMethod<void>(
            'writePng',
            png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
          );
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
    }
  } on Problem {
    rethrow;
  } catch (_) {
    throw const Problem(
      'Use text or a supported image here. Use file transfer for other media.',
    );
  } finally {
    buffer.dispose();
  }
}
