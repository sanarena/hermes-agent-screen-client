import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'hermes.dart';
import 'sftp_actions.dart';

// A receiving window can request only items explicitly copied or dropped.
// Keep the authenticated channel in the source window.
class SftpParcel {
  final SftpClient client;
  final String base;
  final _nodes = <(String, SftpName)>[];
  final _children = <int, List<Map>>{};
  late final List<Map> roots;
  final idle = Stopwatch()..start();
  SftpParcel(this.client, this.base, List<SftpName> items) {
    roots = [for (final entry in items) _add(base, entry)];
  }

  Map _add(String dir, SftpName e) {
    if (_nodes.length >= 100000) throw const Problem('Select fewer items.');
    if (!e.attr.isDirectory && (!e.attr.isFile || e.attr.size == null)) {
      throw const Problem('Unsupported file or symbolic link.');
    }
    final id = _nodes.length;
    _nodes.add((remoteChild(dir, e.filename), e));
    return {
      'id': id,
      'name': e.filename,
      'dir': e.attr.isDirectory,
      'size': e.attr.size,
      'mode': e.attr.mode!.value,
    };
  }

  Future<Object> pull(int id, int offset) async {
    idle.reset();
    final (path, item) = _nodes[id];
    Future<void> verify() async {
      if (!sameSftpItem(
            item.attr,
            await client.stat(path, followLink: false),
          ) ||
          await client.absolute(path) != path) {
        throw const Problem('Source changed. Copy again.');
      }
    }

    await verify();
    if (item.attr.isDirectory) {
      if (_children.containsKey(id)) return _children[id]!;
      final entries = await client.listdir(path);
      final result = [
        for (final e in entries)
          if (e.filename != '.' && e.filename != '..') _add(path, e),
      ];
      await verify();
      return _children[id] = result;
    }
    final size = item.attr.size!;
    if (offset < 0 || offset > size) throw const Problem('Invalid range.');
    final length = min(512 * 1024, size - offset);
    if (length == 0) return Uint8List(0);
    final input = await client.open(path);
    try {
      if (!sameSftpItem(item.attr, await input.stat())) {
        throw const Problem('Source file changed.');
      }
      final chunk = await input.readBytes(offset: offset, length: length);
      if (chunk.length != length) throw const Problem('Source file changed.');
      if (offset + length == size) await verify();
      return chunk;
    } finally {
      await input.close();
    }
  }
}
