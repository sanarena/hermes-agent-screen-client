import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';

import 'hermes.dart';

const fileBridge = MethodChannel('dev.hermesscreens/files');
bool get stagedFiles => Platform.isAndroid || Platform.isIOS;
bool get separateFolderPicker => pcDesktop || Platform.isAndroid;

Future<String?> chooseSshKey() async {
  if (Platform.isAndroid) {
    final bytes = await fileBridge.invokeMethod<Uint8List>('pickKeyBytes');
    return bytes == null ? null : utf8.decode(bytes);
  }
  String? path;
  if (pcDesktop) {
    path = (await FileSelectorPlatform.instance.openFile(
      confirmButtonText: 'Import key',
    ))?.path;
  } else {
    final paths = await fileBridge.invokeListMethod<String>('pickKey');
    if (paths == null || paths.isEmpty) return null;
    path = paths.single;
  }
  if (path == null) return null;
  final file = File(path);
  try {
    if (await file.length() > 256 * 1024) {
      throw const Problem('Choose a private key smaller than 256 KiB.');
    }
    return await file.readAsString();
  } finally {
    await discardImports([path]);
  }
}

Future<List<String>?> chooseWorkspace({bool folder = false}) async {
  if (!separateFolderPicker) return fileBridge.invokeListMethod<String>('pick');
  if (!folder) return choosePeerFiles();
  if (Platform.isAndroid) {
    return fileBridge.invokeListMethod<String>('pickFolder');
  }
  final dir = await FileSelectorPlatform.instance.getDirectoryPathWithOptions(
    const FileDialogOptions(confirmButtonText: 'Send folder'),
  );
  return dir == null ? null : [dir];
}

// Only pass copies from the picker, never paths supplied by drag and drop.
Future<void> discardImports(List<String> paths) async {
  if (!stagedFiles || paths.isEmpty) return;
  if (Platform.isAndroid) {
    await fileBridge.invokeMethod<void>('discard', paths.first);
    return;
  }
  for (final path in paths) {
    try {
      await File(path).delete(recursive: true);
    } on FileSystemException {
      // The OS may already have reclaimed a temporary import.
    }
  }
}

Future<void> finishDownload(String path) async {
  if (!pcDesktop) {
    await fileBridge.invokeMethod<void>(
      stagedFiles ? 'export' : 'reveal',
      path,
    );
  }
}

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

/// Shared by the foreground desktop or file browser. A hidden tab must
/// never unregister a newer tab's native drop target.
class NativeDrops {
  static const channel = MethodChannel('dev.hermesscreens/sftp-drag');
  static Object? owner;
  static void bind(
    Object view,
    bool enabled,
    Future<Object?> Function(MethodCall) handle,
  ) {
    if (enabled) {
      owner = view;
      channel.setMethodCallHandler(handle);
    } else if (owner == view) {
      owner = null;
      channel.setMethodCallHandler(null);
    } else {
      return;
    }
    channel.invokeMethod<void>('enabled', enabled).catchError((_) {});
  }
}
