import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'hermes.dart';
import 'peer_desktop.dart';

/// Inline data only. Never resolve a clipboard file URL for automatic sync.
class ClipboardItem {
  final String kind;
  final Uint8List bytes;
  ClipboardItem(this.kind, this.bytes);
  ClipboardItem.text(String value) : this('text', utf8.encode(value));

  String get text => utf8.decode(bytes);
  bool get isText => kind == 'text';
  // The host and viewer track media writes by revision. Avoid hashing a
  // multi-megabyte movie on the UI isolate just to suppress a text echo.
  late final String? fingerprint = isText
      ? sha256.convert(utf8.encode(text.replaceAll('\r\n', '\n'))).toString()
      : null;

  static String? format(Uint8List bytes) {
    if (bytes.length < 12) return null;
    final start = latin1.decode(Uint8List.sublistView(bytes, 0, 12));
    if (start.startsWith('\x89PNG\r\n\x1a\n')) return 'png';
    if (start.startsWith('\xff\xd8\xff')) return 'jpg';
    if (start.startsWith('GIF8')) return 'gif';
    if (start.startsWith('RIFF') && start.startsWith('WEBP', 8)) return 'webp';
    if (start.startsWith('RIFF') && start.startsWith('WAVE', 8)) return 'wav';
    if (start.startsWith('ftyp', 4)) {
      if (start.startsWith('qt  ', 8)) return 'mov';
      if (start.startsWith('M4A', 8)) return 'm4a';
      return 'mp4';
    }
    if (start.startsWith('ID3') || bytes[0] == 255 && bytes[1] & 224 == 224) {
      return 'mp3';
    }
    return null;
  }

  static ClipboardItem? checked(String? kind, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxMedia || kind == null) return null;
    if (kind == 'text') {
      if (bytes.length > 1024 * 1024 || bytes.contains(0)) return null;
      utf8.decode(bytes);
    } else if (format(bytes) != kind) {
      return null;
    }
    return ClipboardItem(kind, bytes);
  }
}

/// Poll only the OS revision number. Contents are read on a new revision.
class ClipboardBoard {
  const ClipboardBoard();
  static const _media = MethodChannel('dev.hermesscreens/media');
  MethodChannel get _channel =>
      pcDesktop || Platform.isAndroid ? hostPlatform : fileBridge;

  Future<int?> count() => _channel.invokeMethod<int>('count');

  Future<bool?> claim() async => Platform.isMacOS
      ? await fileBridge.invokeMethod<bool>('claimClipboard')
      : true;

  Future<ClipboardItem?> read(int revision, {required bool media}) async {
    if (!pcDesktop &&
        await _channel.invokeMethod<bool>('syncAllowed') != true) {
      return null;
    }
    if (pcDesktop) {
      try {
        if (await _channel.invokeMethod<bool>('hasFiles') == true) return null;
      } on MissingPluginException {
        // Older desktop runners only expose text and images.
      }
    }
    ClipboardItem? item;
    if (media) {
      final image = pcDesktop
          ? await readDesktopImage()
          : await _media.invokeMethod<Uint8List>('readInline');
      if (image != null && image.isNotEmpty && image.length <= maxMedia) {
        final kind = ClipboardItem.format(image);
        if (kind != null) item = ClipboardItem(kind, image);
      }
    }
    if (item == null) {
      final value = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (value == null ||
          value.isEmpty ||
          value.length > 1024 * 1024 ||
          value.contains('\x00')) {
        return null;
      }
      item = ClipboardItem.text(value);
      if (item.bytes.length > 1024 * 1024) return null;
    }
    return revision == await count() ? item : null;
  }

  Future<int?> replace(
    ClipboardItem item,
    int revision,
    bool Function() active, {
    bool viewer = true,
  }) async {
    if (await count() != revision || !active()) return null;
    if (item.isText) {
      if (Platform.isMacOS || Platform.isIOS) {
        return fileBridge.invokeMethod<int>('replaceText', {
          'text': item.text,
          'viewer': viewer,
          'count': revision,
        });
      }
      await Clipboard.setData(ClipboardData(text: item.text));
    } else if (pcDesktop) {
      if (!['png', 'jpg', 'gif', 'webp'].contains(item.kind)) return null;
      await writeDesktopImage(item.bytes, allowed: active);
    } else if (Platform.isMacOS || stagedFiles) {
      return _media.invokeMethod<int>('writeInline', {
        'count': revision,
        'viewer': viewer,
        'kind': item.kind,
        'bytes': item.bytes,
      });
    } else {
      return null;
    }
    return count();
  }
}
