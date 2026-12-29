import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'hermes.dart';
import 'transfers.dart' show validRelativeName;

String childPath(String directory, String name) {
  if (name.contains('/') || !validRelativeName(name)) {
    throw const Problem('Choose a regular file with a safe name.');
  }
  return directory.endsWith('/') ? '$directory$name' : '$directory/$name';
}

// Create the destination exclusively and only clean up files created here.
// Keep a small window of data in flight, independent of total file size.
class SftpTransfer {
  final SftpClient client;
  final void Function(int, int) progress;
  bool _canceled = false;
  bool get canceled => _canceled;
  set canceled(bool value) {
    _canceled = value;
    if (value) resume();
  }

  Completer<void>? _resume;
  void pause() => _resume ??= Completer<void>();
  void resume() {
    _resume?.complete();
    _resume = null;
  }

  Future<void> checkpoint() async {
    while (_resume != null) {
      await _resume!.future;
    }
    check();
  }

  SftpTransfer(this.client, this.progress);

  void check() {
    if (canceled) throw const Problem('Transfer canceled.');
  }

  Future<void> upload(File file, String directory) async {
    final path = childPath(directory, file.uri.pathSegments.last);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const Problem('Choose regular files only.');
    }
    final length = await file.length();
    await checkpoint();
    final remote = await client.open(
      path,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.exclusive,
    );
    var done = 0;
    try {
      try {
        await for (final bytes in file.openRead()) {
          await checkpoint();
          await remote.writeBytes(
            bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
            offset: done,
          );
          done += bytes.length;
          progress(done, length);
        }
        await checkpoint();
        if (done != length) {
          throw const Problem('The file changed during upload.');
        }
      } finally {
        await remote.close();
      }
    } catch (_) {
      try {
        await client.remove(path);
      } catch (_) {}
      rethrow;
    }
  }

  Future<File> download(
    String directory,
    String name,
    Directory folder, {
    String? asName,
  }) async {
    final path = childPath(directory, name);
    final local = File(childPath(folder.path, asName ?? name));
    final attrs = await client.stat(path, followLink: false);
    if (!attrs.isFile || attrs.size == null) {
      throw const Problem('Choose a regular file.');
    }
    final length = attrs.size!;
    await checkpoint();
    final remote = await client.open(path);
    try {
      await local.create(exclusive: true);
      try {
        final output = await local.open(mode: FileMode.write);
        var done = 0;
        try {
          if (length > 0) {
            await for (final chunk in remote.read(length: length)) {
              await checkpoint();
              await output.writeFrom(chunk);
              done += chunk.length;
              progress(done, length);
            }
          }
          await checkpoint();
          if (done != length) {
            throw const Problem('The file changed during download.');
          }
        } finally {
          await output.close();
        }
        return local;
      } catch (_) {
        await local.delete();
        rethrow;
      }
    } finally {
      await remote.close();
    }
  }
}
