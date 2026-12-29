import 'dart:math';

import 'package:dartssh2/dartssh2.dart';

import 'hermes.dart';
import 'sftp.dart';

// Remote names never become local paths. Include dotfiles in folder operations.
bool validRemoteName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains(RegExp(r'[/\\\x00-\x1f\x7f]'));

String remoteChild(String dir, String name) {
  if (!validRemoteName(name)) {
    throw const Problem(
      'Unsupported file name. Choose a single name without a path.',
    );
  }
  return dir == '/' ? '/$name' : '$dir/$name';
}

bool sameSftpItem(SftpFileAttrs a, SftpFileAttrs b) =>
    a.mode?.value == b.mode?.value &&
    a.size == b.size &&
    a.modifyTime == b.modifyTime;

extension SftpActions on SftpTransfer {
  Future<void> _verify(String path, SftpFileAttrs expected) async {
    check();
    final attrs = await client.stat(path, followLink: false);
    if (!sameSftpItem(expected, attrs) ||
        (!attrs.isDirectory && !attrs.isFile)) {
      throw const Problem(
        'Item changed or unsupported. Refresh and select again.',
      );
    }
    check();
  }

  Future<bool> _exists(String path) async {
    try {
      await client.stat(path, followLink: false);
      return true;
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
  }

  Future<void> _publish(String source, String target) async {
    // dartssh2 prefers POSIX rename (overwriting). Use SFTP v3 no-replace
    // semantics on this browser's dedicated channel, even after the stat.
    final extensions = (await client.handshake).extensions;
    const posix = 'posix-rename@openssh.com';
    if (extensions.containsKey(posix)) extensions.remove(posix);
    if (await _exists(target)) {
      throw const Problem('That name is already in use. Choose another name.');
    }
    check();
    await client.rename(source, target);
  }

  Future<void> renameItem(String dir, SftpName item, String name) async {
    final path = remoteChild(dir, item.filename);
    await _verify(path, item.attr);
    await _publish(path, remoteChild(dir, name));
  }

  // Both directories come from REALPATH. Check the entire selection before
  // changing anything, including a paste into a selected folder itself.
  void validatePaste(
    String from,
    List<SftpName> items,
    String into, {
    required bool cut,
  }) {
    if (cut && from == into) {
      throw const Problem('Choose a different folder to move these items.');
    }
    for (final item in items.where((e) => e.attr.isDirectory)) {
      final source = remoteChild(from, item.filename).toLowerCase();
      final dest = into.toLowerCase();
      if (dest == source || dest.startsWith('$source/')) {
        throw const Problem('A folder can’t be pasted inside itself.');
      }
    }
  }

  Future<String> pasteItem(
    String from,
    SftpName item,
    String into, {
    required bool cut,
  }) async {
    validatePaste(from, [item], into, cut: cut);
    final source = remoteChild(from, item.filename);
    await _verify(source, item.attr);
    final name = item.filename;
    if (cut) {
      // A failed rename (including a cross-volume move) leaves the source intact.
      await _publish(source, remoteChild(into, name));
      return name;
    }
    var target = name;
    final dot = item.attr.isFile ? name.lastIndexOf('.') : -1;
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var n = 1; await _exists(remoteChild(into, target)); n++) {
      check();
      target = '$stem copy${n == 1 ? '' : ' $n'}$ext';
    }

    // Only expose a completed tree. Never sweep a destination on failure.
    final random = Random.secure();
    final temp = remoteChild(
      into,
      '.screenrobin-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}',
    );
    final payload = remoteChild(temp, 'content');
    final created = <(String, bool)>[];
    check();
    await client.mkdir(temp, _privateFolder);
    try {
      await _copy(source, payload, item.attr, created);
      await _publish(payload, remoteChild(into, target));
      created.clear();
      return target;
    } finally {
      // Only remove paths created exclusively by this operation.
      for (final (path, directory) in created.reversed) {
        try {
          if (directory) {
            await client.rmdir(path);
          } else {
            await client.remove(path);
          }
        } catch (_) {}
      }
      try {
        await client.rmdir(temp);
      } catch (_) {}
    }
  }

  static final _privateFolder = SftpFileAttrs(
    mode: const SftpFileMode.value(0x1c0),
  ); // 0700

  Future<void> _copy(
    String source,
    String dest,
    SftpFileAttrs attrs,
    List<(String, bool)> created,
  ) async {
    await _verify(source, attrs);
    if (attrs.isDirectory) {
      await client.mkdir(dest, _privateFolder);
      created.add((dest, true));
      for (final entry in await client.listdir(source)) {
        final name = entry.filename;
        if (name == '.' || name == '..') continue;
        await _copy(
          remoteChild(source, name),
          remoteChild(dest, name),
          entry.attr,
          created,
        );
      }
    } else {
      final size = attrs.size;
      if (size == null) throw const Problem('Unknown file size.');
      final input = await client.open(source);
      try {
        final output = await client.open(
          dest,
          mode:
              SftpFileOpenMode.write |
              SftpFileOpenMode.create |
              SftpFileOpenMode.exclusive,
        );
        created.add((dest, false));
        try {
          // Keep the original file's permissions without setuid or setgid.
          await output.setStat(
            SftpFileAttrs(mode: SftpFileMode.value(attrs.mode!.value & 0x1ff)),
          );
          var done = 0;
          if (size > 0) {
            await for (final bytes in input.read(length: size)) {
              check();
              await output.writeBytes(bytes, offset: done);
              done += bytes.length;
              progress(done, size);
            }
          }
          if (done != size) throw const Problem('File changed during copy.');
        } finally {
          await output.close();
        }
      } finally {
        await input.close();
      }
    }
    await _verify(source, attrs);
  }

  Future<void> deleteItem(String dir, SftpName item) async {
    final path = remoteChild(dir, item.filename);
    check();
    // Unlink a nested link itself, never traverse its target.
    if (item.attr.isSymbolicLink &&
        (await client.stat(path, followLink: false)).isSymbolicLink) {
      check();
      await client.remove(path);
      return;
    }
    await _verify(path, item.attr);
    if (item.attr.isDirectory) {
      for (final entry in await client.listdir(path)) {
        if (entry.filename == '.' || entry.filename == '..') continue;
        await deleteItem(path, entry);
      }
      check();
      await client.rmdir(path);
    } else {
      await client.remove(path);
    }
  }
}
