import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart'
    show AEADParameters, AESEngine, GCMBlockCipher, KeyParameter;

import 'hermes.dart';
import 'library.dart';

typedef SavedPreview = ({DateTime taken, Uint8List bytes});

/// Optional local cache. Only the library writes files, even on multi-window
/// desktops. Serialization keeps a late capture from undoing a forget/clear.
class DevicePreviewStore {
  DevicePreviewStore({this.directory});
  final Directory? directory;
  static const maxBytes = 5 * 1024 * 1024;
  static const _keyName = 'device-preview-key-v1';
  Uint8List? _key;
  Future<void> _queue = Future.value();

  Future<T?> _run<T>(Future<T> Function(Directory) action) {
    final task = _queue.then<T?>((_) async {
      try {
        final root = directory ?? await getApplicationCacheDirectory();
        return await action(Directory('${root.path}/device-previews-v1'));
      } catch (_) {
        // No cache is preferable to a failed connection or a plaintext file.
        return null;
      }
    });
    _queue = task.then((_) {});
    return task;
  }

  static Uint8List _random(int count) {
    final rng = Random.secure();
    return Uint8List.fromList(List.generate(count, (_) => rng.nextInt(256)));
  }

  Future<Uint8List> _secret() async {
    if (_key != null) return _key!;
    final saved = await Server.storage.read(key: _keyName);
    if (saved != null) return _key = base64Decode(saved);
    final key = _random(32);
    await Server.storage.write(key: _keyName, value: base64Encode(key));
    return _key = key;
  }

  // Keep the isolate closures in static functions so they never capture
  // the store's I/O queue, which cannot cross an isolate boundary.
  static Future<Uint8List> _seal(
    String id,
    Uint8List key,
    SavedPreview preview,
  ) => Isolate.run(() {
    final nonce = _random(12);
    final stamp = ByteData(8)
      ..setInt64(0, preview.taken.millisecondsSinceEpoch);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        true,
        AEADParameters(KeyParameter(key), 128, nonce, utf8.encode(id)),
      );
    return (BytesBuilder(copy: false)
          ..add(nonce)
          ..add(
            cipher.process(
              (BytesBuilder(copy: false)
                    ..add(stamp.buffer.asUint8List())
                    ..add(preview.bytes))
                  .takeBytes(),
            ),
          ))
        .takeBytes();
  });

  static Future<SavedPreview> _open(String id, Uint8List key, Uint8List data) =>
      Isolate.run(() {
        final cipher = GCMBlockCipher(AESEngine())
          ..init(
            false,
            AEADParameters(
              KeyParameter(key),
              128,
              data.sublist(0, 12),
              utf8.encode(id),
            ),
          );
        final payload = cipher.process(Uint8List.sublistView(data, 12));
        return (
          taken: DateTime.fromMillisecondsSinceEpoch(
            ByteData.sublistView(payload).getInt64(0),
          ),
          bytes: Uint8List.sublistView(payload, 8),
        );
      });

  Future<SavedPreview?> read(String id) => _run<SavedPreview?>((dir) async {
    final file = File('${dir.path}/${digest(id)}');
    if (!await file.exists() || await file.length() > maxBytes + 36) {
      return null;
    }
    final bytes = await file.readAsBytes();
    final key = await _secret();
    return _open(id, key, bytes);
  });

  Future<void> write(String id, SavedPreview preview) => _run((dir) async {
    if (preview.bytes.length > maxBytes) return;
    final key = await _secret();
    final bytes = await _seal(id, key, preview);
    await dir.create(recursive: true);
    final file = File('${dir.path}/${digest(id)}.tmp');
    await file.writeAsBytes(bytes);
    await file.rename('${dir.path}/${digest(id)}');
    final entries = <(File, FileStat)>[];
    await for (final item in dir.list(followLinks: false)) {
      if (item is File) entries.add((item, await item.stat()));
    }
    entries.sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
    int size = 0;
    for (final (i, entry) in entries.indexed) {
      size += entry.$2.size;
      if (i >= 32 || size > 32 * 1024 * 1024) await entry.$1.delete();
    }
  });

  Future<void> forget(String id) => _run((dir) async {
    final file = File('${dir.path}/${digest(id)}');
    if (await file.exists()) await file.delete();
  });

  Future<void> clear() => _run((dir) async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });
}
