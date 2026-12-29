import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show listEquals;

import 'hermes.dart';
import 'sftp_actions.dart';

const editLimit = 2 * 1024 * 1024;
String plainText(Uint8List bytes) {
  if (bytes.length > editLimit || bytes.contains(0)) {
    throw const Problem('Choose a UTF-8 text file up to 2 MB.');
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw const Problem('This file is not UTF-8 text.');
  }
}

Future<Uint8List> readDocument(
  SftpClient client,
  String path,
  SftpFileAttrs expected,
  int limit,
) async {
  final size = expected.size;
  if (!expected.isFile || size == null || size < 0 || size > limit) {
    throw Problem('Preview limit is ${limit ~/ 1024 ~/ 1024} MB.');
  }
  final before = await client.stat(path, followLink: false);
  if (!sameSftpItem(before, expected) || await client.absolute(path) != path) {
    throw const Problem('File changed. Refresh and try again.');
  }
  final f = await client.open(path);
  try {
    if (!sameSftpItem(before, await f.stat())) {
      throw const Problem('File changed. Refresh and try again.');
    }
    final data = await f.readBytes(length: size + 1);
    if (data.length != size || !sameSftpItem(before, await f.stat())) {
      throw const Problem('File changed while reading.');
    }
    return data;
  } finally {
    await f.close();
  }
}

// Use a separate SFTP channel. The browser intentionally disables overwrite
// renames on its own channel for ordinary copy/move operations.
class RemoteDocument {
  final SftpClient client;
  final String dir, name;
  SftpFileAttrs attrs;
  Uint8List original;
  RemoteDocument(this.client, this.dir, this.name, this.attrs, this.original);
  String get path => remoteChild(dir, name);

  Future<String> save(Uint8List data, {bool copy = false}) async {
    plainText(data);
    if (await client.absolute(dir) != dir) {
      throw const Problem('Folder changed. Reopen this file.');
    }
    if (!copy &&
        (await client.handshake).extensions['posix-rename@openssh.com'] !=
            '1') {
      throw const Problem(
        'This server lacks atomic replacement. Save a separate copy.',
      );
    }
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final folder = remoteChild(dir, '.screenrobin-edit-$token');
    final temp = remoteChild(folder, 'content');
    final target = copy
        ? remoteChild(dir, '$name.edited-${token.substring(0, 6)}')
        : path;
    await client.mkdir(
      folder,
      SftpFileAttrs(mode: const SftpFileMode.value(0x1c0)),
    );
    bool created = false;
    try {
      final f = await client.open(
        temp,
        mode:
            SftpFileOpenMode.create |
            SftpFileOpenMode.write |
            SftpFileOpenMode.exclusive,
      );
      created = true;
      try {
        if (data.isNotEmpty) await f.writeBytes(data);
        final actual = await f.stat();
        if (!copy &&
            (actual.userID != attrs.userID ||
                actual.groupID != attrs.groupID ||
                (attrs.mode!.value & 0xe00) != 0)) {
          throw const Problem(
            'Ownership or special permissions cannot be preserved. Save a separate copy.',
          );
        }
        await f.setStat(
          SftpFileAttrs(
            mode: SftpFileMode.value(copy ? 0x180 : attrs.mode!.value & 0x1ff),
          ),
        );
      } finally {
        await f.close();
      }
      if (!copy) {
        final latest = await readDocument(client, path, attrs, editLimit);
        final current = await client.stat(path, followLink: false);
        if (!listEquals(latest, original) ||
            !sameSftpItem(current, attrs) ||
            current.userID != attrs.userID ||
            current.groupID != attrs.groupID) {
          throw const Problem(
            'Remote content changed. Reload or save a separate copy.',
          );
        }
      } else {
        // SFTP v3 rename will refuse a collision.
        (await client.handshake).extensions.remove('posix-rename@openssh.com');
      }
      await client.rename(temp, target);
      created = false;
      if (!copy) {
        original = data;
        attrs = await client.stat(path, followLink: false);
      }
      return target;
    } finally {
      if (created) {
        try {
          await client.remove(temp);
        } catch (_) {}
      }
      try {
        await client.rmdir(folder);
      } catch (_) {}
    }
  }
}
