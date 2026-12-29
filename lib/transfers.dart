import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'peer_desktop.dart';

import 'hermes.dart';
import 'session.dart';

export 'peer_desktop.dart' show fileBridge;

const chunkSize = 512 * 1024, batchMax = 512 * 1024 * 1024;
String localName(String path, {bool? windows}) =>
    File(path).path.split((windows ?? Platform.isWindows) ? '\\' : '/').last;

bool validRelativeName(String name, {bool? windows}) {
  final parts = name.split('/');
  return parts.length <= 32 &&
      utf8.encode(name).length <= 2048 &&
      parts.every(
        (p) =>
            p.isNotEmpty &&
            !p.startsWith('.') &&
            (!(windows ?? Platform.isWindows) ||
                (!RegExp(r'[<>"|?*]|[. ]$').hasMatch(p) &&
                    !RegExp(
                      r'^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³]) *(?:\.|$)',
                      caseSensitive: false,
                    ).hasMatch(p))) &&
            !RegExp(r'[\\:\x00-\x1f]').hasMatch(p) &&
            utf8.encode(p).length <= 255,
      );
}

class TransferBatch {
  final Session session;
  final List<String>? sources;
  final String? destination;
  final progress = ValueNotifier<(String, double)>(('Preparing…', 0));
  bool canceled = false, finishing = false;
  String? token;
  late final identity = Map<String, dynamic>.from(session.target);
  TransferBatch(this.session, {this.sources, this.destination});
  void check() {
    if (canceled) throw const Problem('Transfer canceled.');
    if (!session.canSend ||
        session.viewer != identity['viewer_id'] ||
        session.target['display'] != identity['display']) {
      throw const Problem('Control changed. Transfer stopped.');
    }
  }

  Future<Json> call(String op, [Json? args]) async {
    check();
    final result = await session.api.request(
      '/api/plugins/agent-screens/workspace',
      body: {...identity, 'op': op, 'token': ?token, ...?args},
    );
    // Keep the handle even if Cancel arrived during the first round trip.
    // The finally block must release the host's reservation in that case.
    if (op == 'send' || op == 'receive') token = result['token'];
    if (op != 'finish') check();
    return result;
  }

  Future<String> run() async {
    final upload = sources != null;
    final manifest = <Json>[];
    final local = <String, String>{};
    int total = 0, sent = 0;
    void add(String name, int size) {
      if (!validRelativeName(name) ||
          manifest.length >= 1024 ||
          size < -1 ||
          local.containsKey(name.toLowerCase())) {
        throw const Problem(
          'Invalid or duplicate name, or more than 1024 items.',
        );
      }
      total += max(0, size);
      if (total > batchMax) {
        throw const Problem('Choose up to 512 MiB at a time.');
      }
      manifest.add({'name': name, 'size': size});
    }

    Future<void> scan(String path, String relative) async {
      check();
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        add(relative, -1);
        local[relative.toLowerCase()] = path;
        await for (final child in Directory(path).list(followLinks: false)) {
          final name = localName(child.path);
          if (!name.startsWith('.') && child is! Link) {
            await scan(child.path, '$relative/$name');
          }
        }
      } else if (type == FileSystemEntityType.file) {
        add(relative, await File(path).length());
        local[relative.toLowerCase()] = path;
      } else {
        throw const Problem('Choose regular files or folders.');
      }
    }

    Directory? partial;
    try {
      if (upload) {
        for (final path in sources!) {
          await scan(path, localName(path));
        }
        await call('send', {'entries': manifest});
      } else {
        final response = await call('receive');
        for (final entry in response['entries']) {
          add(entry['name'], entry['size']);
          local[entry['name'].toString().toLowerCase()] = '';
        }
        if (manifest.isEmpty) {
          throw const Problem(
            'Outbox is empty. Put files there on the remote screen first.',
          );
        }
        partial = await Directory(destination!).createTemp('.incoming-');
      }
      for (int index = 0; index < manifest.length; index++) {
        check();
        final String name = manifest[index]['name'];
        final int size = manifest[index]['size'];
        final path = upload
            ? local[name.toLowerCase()]!
            : '${partial!.path}/$name';
        if (size < 0) {
          if (!upload) await Directory(path).create(recursive: true);
          continue;
        }
        final file = File(path);
        if (!upload) {
          await file.parent.create(recursive: true);
          await file.create(exclusive: true);
        }
        final handle = await file.open(
          mode: upload ? FileMode.read : FileMode.write,
        );
        try {
          for (int offset = 0; offset < size;) {
            final n = min(size - offset, chunkSize);
            final args = {'index': index, 'offset': offset};
            if (upload) {
              final bytes = await handle.read(n);
              if (bytes.length != n) {
                throw const Problem('File changed during transfer.');
              }
              await call('write', {...args, 'data': base64Encode(bytes)});
            } else {
              final bytes = base64Decode((await call('read', args))['data']);
              if (bytes.length != n) throw const Problem('Incomplete file.');
              await handle.writeFrom(bytes);
            }
            offset += n;
            sent += n;
            progress.value = (name, sent / max(1, total));
          }
        } finally {
          await handle.close();
        }
      }
      check();
      finishing = true;
      progress.value = ('Finishing…', 1);
      await call('finish');
      token = null;
      if (partial != null) {
        final folder = await partial.rename(
          '$destination/ScreenRobin ${DateTime.now().millisecondsSinceEpoch}',
        );
        partial = null;
        if (stagedFiles) {
          try {
            await fileBridge.invokeMethod('export', folder.path);
          } on PlatformException catch (e) {
            if (e.code == 'cancelled') throw const Problem('Save canceled.');
            rethrow;
          } finally {
            await folder.delete(recursive: true);
          }
        } else if (Platform.isMacOS) {
          await fileBridge.invokeMethod('reveal', folder.path);
        }
      }
      return upload
          ? 'Sent to the remote Inbox for ${session.profile}'
          : 'Received ${manifest.length} items';
    } finally {
      if (partial != null && await partial.exists()) {
        await partial.delete(recursive: true);
      }
      if (token != null) {
        try {
          await session.api
              .request(
                '/api/plugins/agent-screens/workspace',
                body: {...identity, 'op': 'cancel', 'token': token},
              )
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
    }
  }
}

class TransferDialog extends StatefulWidget {
  final Session session;
  final List<String>? sources;
  final String? destination;
  const TransferDialog(
    this.session, {
    this.sources,
    this.destination,
    super.key,
  });
  @override
  State<TransferDialog> createState() => _TransferState();
}

class _TransferState extends State<TransferDialog> {
  late TransferBatch batch;
  String? error;
  @override
  void initState() {
    super.initState();
    begin();
  }

  Future<void> begin() async {
    batch = TransferBatch(
      widget.session,
      sources: widget.sources,
      destination: widget.destination,
    );
    error = null;
    try {
      final success = await batch.run();
      if (mounted) Navigator.pop(context, success);
    } catch (e) {
      if (!mounted) return;
      if (batch.canceled) {
        Navigator.pop(context);
        return;
      }
      setState(
        () => error = e is FileSystemException
            ? 'Check folder access and free space.'
            : e is Problem && e.code == 404
            ? 'Update the Agent Screens plugin.'
            : explain(e),
      );
    }
  }

  @override
  void dispose() {
    batch.canceled = true;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: ValueListenableBuilder(
      valueListenable: batch.progress,
      builder: (_, v, _) => AlertDialog(
        title: Text(widget.sources == null ? 'Receive files' : 'Send files'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(error ?? v.$1, maxLines: 4, overflow: TextOverflow.ellipsis),
            if (error == null) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: v.$2),
              Text('${(100 * v.$2).floor()}%'),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: error == null && (batch.finishing || batch.canceled)
                ? null
                : () {
                    if (error != null) {
                      Navigator.pop(context);
                    } else {
                      setState(() => batch.canceled = true);
                    }
                  },
            child: Text(
              error != null
                  ? 'Close'
                  : batch.finishing
                  ? 'Finishing…'
                  : batch.canceled
                  ? 'Canceling…'
                  : 'Cancel',
            ),
          ),
          if (error != null)
            FilledButton(
              onPressed: () {
                begin();
                setState(() {});
              },
              child: const Text('Retry'),
            ),
        ],
      ),
    ),
  );
}
